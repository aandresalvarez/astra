import Foundation
import SwiftData
import Testing
import ASTRACore
import ASTRAModels
@testable import ASTRAPersistence
@testable import ASTRA

private func makeInferredValidationContainer() throws -> ModelContainer {
    let schema = ASTRASchema.current
    let config = ModelConfiguration(isStoredInMemoryOnly: true)
    return try ModelContainer(for: schema, migrationPlan: ASTRAMigrationPlan.self, configurations: [config])
}

@Suite("Task inferred validation")
@MainActor
struct TaskInferredValidationServiceTests {
    @Test("inferred validation suggests artifact and optional content checks")
    func inferredValidationSuggestsArtifactAndContentChecks() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(atPath: fixture.root) }
        try "<html><body><h1>Masterball Solver</h1></body></html>".write(
            toFile: (fixture.folder as NSString).appendingPathComponent("index.html"),
            atomically: true,
            encoding: .utf8
        )

        let suggestion = try #require(TaskInferredValidationService.suggestion(for: fixture.task))
        let assertions = try #require(suggestion.plan.validationContract?.assertions)

        #expect(suggestion.artifactCount == 1)
        #expect(assertions.contains {
            $0.method == .artifact &&
                $0.required &&
                $0.path == "index.html"
        })
        #expect(assertions.contains {
            $0.method == .textContains &&
                !$0.required &&
                $0.evidenceQuery?.localizedCaseInsensitiveContains("Masterball") == true
        })
        #expect(assertions.contains {
            $0.method == .browserBehavior &&
                !$0.required &&
                $0.path == "index.html"
        })
    }

    @Test("inferred validation records mission control contract without approved plan")
    func inferredValidationRecordsMissionControlContractWithoutApprovedPlan() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(atPath: fixture.root) }
        try "<html><body><h1>Masterball Solver</h1></body></html>".write(
            toFile: (fixture.folder as NSString).appendingPathComponent("index.html"),
            atomically: true,
            encoding: .utf8
        )

        let result = await TaskInferredValidationService.run(
            task: fixture.task,
            modelContext: fixture.context
        )

        #expect(result.didRun)
        #expect(result.canComplete)
        #expect(fixture.task.events.contains { $0.type == TaskValidationEventTypes.contractPassed })

        TaskContextStateManager.refresh(task: fixture.task)
        let state = try #require(TaskContextStateManager.load(taskFolder: fixture.folder))
        let contract = try #require(state.validationContract)
        #expect(contract.status == "passed")
        #expect(contract.requiredTotal == 1)
        #expect(contract.requiredPassed == 1)
        #expect(contract.assertions.contains {
            $0.method == TaskValidationAssertionMethod.artifact.rawValue &&
                $0.status == "passed"
        })

        let mission = try #require(MissionControlPresentation.build(
            task: fixture.task,
            planState: .empty,
            state: state
        ))
        #expect(mission.validationSummary == "passed: 1/1 required, 3 assertions")
        #expect(mission.statusTitle == "Verified")
    }

    @Test("inferred validation discovers artifacts in the admitted execution root")
    func inferredValidationUsesExecutionRootOverride() async throws {
        let fixture = try makeFixture()
        let executionRoot = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("astra-inferred-execution-\(UUID().uuidString)", isDirectory: true)
        defer {
            try? FileManager.default.removeItem(atPath: fixture.root)
            try? FileManager.default.removeItem(at: executionRoot)
        }
        try FileManager.default.createDirectory(at: executionRoot, withIntermediateDirectories: true)
        let artifact = executionRoot.appendingPathComponent("index.html")
        let content = "<html><body><h1>Masterball Solver</h1></body></html>"
        try content.write(to: artifact, atomically: true, encoding: .utf8)
        fixture.run.appendFileChange(StoredFileChange(
            path: artifact.path,
            changeType: StoredFileChangeKind.write.rawValue,
            content: content,
            oldString: nil,
            newString: nil,
            timestamp: Date()
        ))

        let result = await TaskInferredValidationService.run(
            task: fixture.task,
            modelContext: fixture.context,
            workspacePath: executionRoot.path
        )

        #expect(result.didRun)
        #expect(result.canComplete)
        #expect(fixture.task.events.contains {
            $0.type == TaskValidationEventTypes.assertionPassed
                && $0.payload.contains("index.html")
        })
    }

    @Test("inferred validation is unavailable without artifacts")
    func inferredValidationUnavailableWithoutArtifacts() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(atPath: fixture.root) }

        #expect(TaskInferredValidationService.suggestion(for: fixture.task) == nil)
    }

    @Test("automatic baseline records inferred verification for completed manual artifacts")
    func automaticBaselineRecordsInferredVerificationForCompletedManualArtifacts() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(atPath: fixture.root) }
        try "Masterball notes".write(
            toFile: (fixture.folder as NSString).appendingPathComponent("notes.txt"),
            atomically: true,
            encoding: .utf8
        )

        #expect(TaskInferredValidationService.shouldRunAutomaticBaseline(for: fixture.task))

        let result = await TaskInferredValidationService.runAutomaticBaselineIfNeeded(
            task: fixture.task,
            modelContext: fixture.context
        )

        #expect(result.didRun)
        #expect(result.canComplete)
        #expect(fixture.task.events.contains { $0.type == TaskValidationEventTypes.contractCreated })
        #expect(fixture.task.events.contains { $0.type == TaskValidationEventTypes.contractPassed })
    }

    @Test("A missed file event cannot make the automatic baseline require a missing file")
    func automaticBaselineListsArtifactsFromARealWalk() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(atPath: fixture.root) }
        let folder = fixture.folder
        try "Masterball notes".write(
            toFile: (folder as NSString).appendingPathComponent("notes.txt"), atomically: true, encoding: .utf8)
        let bulk = URL(fileURLWithPath: folder).appendingPathComponent("zbulk", isDirectory: true)
        try FileManager.default.createDirectory(at: bulk, withIntermediateDirectories: true)
        for index in 0..<TaskFolderInventory.shared.minimumWatchedFileCount {
            try Data("b".utf8).write(to: bulk.appendingPathComponent("f\(index).txt"))
        }
        func inventoryRead() -> [TaskGeneratedFileEntry] {
            TaskFolderInventory.shared.entries(in: folder, fileManager: .default, isCancelled: { false }) ?? []
        }
        _ = inventoryRead()
        _ = inventoryRead()
        #expect(TaskFolderInventory.shared.isWatchingForTesting(folder))
        // Past the window in which recent writes are re-read on every read.
        try await Task.sleep(for: .milliseconds(1_300))
        let kept = inventoryRead()
        let notes = try #require(kept.first { $0.path.hasSuffix("/notes.txt") })
        // As a delete FSEvents never delivered would leave it.
        let ghost = TaskGeneratedFileEntry(
            verifiedPath: (notes.path as NSString).deletingLastPathComponent + "/a_ghost.txt", modifiedAt: Date())
        TaskFolderInventory.shared.overwriteKeptListForTesting(folder, [ghost] + kept)
        #expect(inventoryRead().contains { $0.path.hasSuffix("/a_ghost.txt") }, "the kept list has it")

        let result = await TaskInferredValidationService.runAutomaticBaselineIfNeeded(
            task: fixture.task,
            modelContext: fixture.context
        )

        #expect(result.didRun)
        #expect(result.canComplete, "no required artifact names the file that is gone")
    }

    @Test("A stopped settlement does not list the task folder for the automatic baseline")
    func automaticBaselineSkipsOnceSettlementIsStopped() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(atPath: fixture.root) }
        try "Masterball notes".write(
            toFile: (fixture.folder as NSString).appendingPathComponent("notes.txt"), atomically: true, encoding: .utf8)
        let scope = RuntimeSettlementExecutionScope(mayLaunch: true)
        scope.cancel()

        let result = await RuntimeSettlementExecutionScope.$current.withValue(scope) {
            await TaskInferredValidationService.runAutomaticBaselineIfNeeded(
                task: fixture.task,
                modelContext: fixture.context
            )
        }

        #expect(!result.didRun, "stopped during the walk: no listing on the main actor after it")
        #expect(!fixture.task.events.contains { $0.type == TaskValidationEventTypes.contractCreated })
    }

    @Test("automatic baseline skips when a validation contract already exists")
    func automaticBaselineSkipsWhenValidationContractAlreadyExists() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(atPath: fixture.root) }
        try "Masterball notes".write(
            toFile: (fixture.folder as NSString).appendingPathComponent("notes.txt"),
            atomically: true,
            encoding: .utf8
        )
        fixture.context.insert(TaskEvent(
            task: fixture.task,
            type: TaskValidationEventTypes.contractCreated,
            payload: "{}"
        ))

        let result = await TaskInferredValidationService.runAutomaticBaselineIfNeeded(
            task: fixture.task,
            modelContext: fixture.context
        )

        #expect(!result.didRun)
        #expect(!fixture.task.events.contains { $0.type == TaskValidationEventTypes.contractPassed })
    }

    @Test("automatic baseline skips after terminal deliverable verification")
    func automaticBaselineSkipsAfterTerminalDeliverableVerification() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(atPath: fixture.root) }
        try "Masterball notes".write(
            toFile: (fixture.folder as NSString).appendingPathComponent("notes.txt"),
            atomically: true,
            encoding: .utf8
        )
        fixture.context.insert(TaskEvent(
            task: fixture.task,
            type: TaskDeliverableVerificationEventTypes.passed,
            payload: "{}"
        ))

        let result = await TaskInferredValidationService.runAutomaticBaselineIfNeeded(
            task: fixture.task,
            modelContext: fixture.context
        )

        #expect(!result.didRun)
        #expect(!fixture.task.events.contains { $0.type == TaskValidationEventTypes.contractPassed })
    }

    @Test("automatic baseline can strengthen deliverable review-needed evidence")
    func automaticBaselineCanStrengthenDeliverableReviewNeededEvidence() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(atPath: fixture.root) }
        try "Masterball notes".write(
            toFile: (fixture.folder as NSString).appendingPathComponent("notes.txt"),
            atomically: true,
            encoding: .utf8
        )
        fixture.context.insert(TaskEvent(
            task: fixture.task,
            type: TaskDeliverableVerificationEventTypes.reviewNeeded,
            payload: "{}"
        ))

        let result = await TaskInferredValidationService.runAutomaticBaselineIfNeeded(
            task: fixture.task,
            modelContext: fixture.context
        )

        #expect(result.didRun)
        #expect(result.canComplete)
        #expect(fixture.task.events.contains { $0.type == TaskValidationEventTypes.contractPassed })
    }

    @Test("Automatic baseline respects historical and pending exact evidence types", arguments: [
        TaskValidationEventTypes.contractCreated,
        TaskValidationEventTypes.contractUpdated,
        TaskValidationEventTypes.contractPassed,
        TaskValidationEventTypes.contractFailed,
        TaskValidationEventTypes.contractOverridden,
        TaskDeliverableVerificationEventTypes.passed,
        TaskDeliverableVerificationEventTypes.failed
    ])
    func automaticBaselineRespectsPendingEvidence(type: String) throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(atPath: fixture.root) }
        try "Masterball notes".write(
            toFile: (fixture.folder as NSString).appendingPathComponent("notes.txt"),
            atomically: true, encoding: .utf8
        )
        let other = AgentTask(title: "Other", goal: "Unrelated validation")
        fixture.context.insert(other)
        fixture.context.insert(TaskEvent(task: other, type: type, payload: "{}"))
        try fixture.context.save()
        #expect(TaskInferredValidationService.shouldRunAutomaticBaseline(for: fixture.task))

        // Older evidence without a run binding still suppresses inferred validation.
        let evidence = TaskEvent(task: fixture.task, type: type, payload: "{}")
        fixture.context.insert(evidence)
        #expect(!TaskInferredValidationService.shouldRunAutomaticBaseline(for: fixture.task))
        try fixture.context.save()
        #expect(!TaskInferredValidationService.shouldRunAutomaticBaseline(for: fixture.task))

        evidence.type = "validation.future"
        #expect(TaskInferredValidationService.shouldRunAutomaticBaseline(for: fixture.task))
        fixture.context.rollback()
        #expect(!TaskInferredValidationService.shouldRunAutomaticBaseline(for: fixture.task))
        fixture.context.delete(evidence)
        #expect(TaskInferredValidationService.shouldRunAutomaticBaseline(for: fixture.task))
        fixture.context.rollback()
        #expect(!TaskInferredValidationService.shouldRunAutomaticBaseline(for: fixture.task))
    }

    private func makeFixture() throws -> (
        root: String,
        context: ModelContext,
        folder: String,
        task: AgentTask,
        run: TaskRun
    ) {
        let root = try temporaryRoot()
        let container = try makeInferredValidationContainer()
        let context = ModelContext(container)
        let workspace = Workspace(name: "Inferred Validation", primaryPath: root)
        let task = AgentTask(
            title: "Create Masterball puzzle web solver",
            goal: "create a web page with a masterball and a solver in javascript",
            workspace: workspace
        )
        let run = TaskRun(task: task)
        run.startedAt = Date().addingTimeInterval(-30)
        run.completedAt = Date()
        run.status = .completed
        run.stopReason = "completed"
        task.status = .completed
        context.insert(workspace)
        context.insert(task)
        context.insert(run)
        let folder = try TaskWorkspaceAccess(task: task).ensureTaskFolder()
        return (root, context, folder, task, run)
    }

    private func temporaryRoot() throws -> String {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("astra-inferred-validation-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url.path
    }
}
