import Foundation
import SwiftData
import Testing
import ASTRAModels
import ASTRAPersistence
@testable import ASTRA

private func makeTaskOutputDiscoveryContainer() throws -> ModelContainer {
    let schema = ASTRASchema.current
    let config = ModelConfiguration(isStoredInMemoryOnly: true)
    return try ModelContainer(for: schema, migrationPlan: ASTRAMigrationPlan.self, configurations: [config])
}

@Suite("Task output discovery")
@MainActor
struct TaskOutputDiscoveryTests {
    @Test("Discovery timing separates background work from queue and actor-resume delay")
    func discoveryPhaseTiming() async {
        let prepared = await TaskOutputDiscovery.prepareAsync(in: "")
        let phases = prepared.phaseMilliseconds(resumedAt: prepared.finishedAt + 50_000_000)
        #expect(prepared.files.isEmpty)
        #expect(phases["output_discovery_resume"] == 50)
        #expect(phases["output_discovery_queue"]! >= 0)
        #expect(phases["output_discovery_io"]! >= 0)
        let total = phases.values.reduce(0, +)
        #expect(abs(total - Double(prepared.finishedAt + 50_000_000 - prepared.requestedAt) / 1_000_000) < 0.0001)
    }

    @Test("run-scoped workspace scan finds unrecorded workspace-root artifacts")
    func runScopedWorkspaceScanFindsUnrecordedWorkspaceRootArtifacts() throws {
        let fixture = try makeFixture(goal: "Create ./test_results.txt")
        defer { try? FileManager.default.removeItem(atPath: fixture.root) }

        let results = (fixture.root as NSString).appendingPathComponent("test_results.txt")
        try "8 passed, 0 failed".write(toFile: results, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes(
            [.modificationDate: fixture.run.startedAt.addingTimeInterval(10)],
            ofItemAtPath: results
        )

        let files = TaskOutputDiscovery.files(for: fixture.task, run: fixture.run)

        #expect(files.contains { $0.path == results && $0.relativePath == "test_results.txt" })
    }

    @Test("run-scoped workspace scan ignores stale workspace files")
    func runScopedWorkspaceScanIgnoresStaleWorkspaceFiles() throws {
        let fixture = try makeFixture(goal: "Create ./fresh.txt")
        defer { try? FileManager.default.removeItem(atPath: fixture.root) }

        let stale = (fixture.root as NSString).appendingPathComponent("stale.txt")
        try "old".write(toFile: stale, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes(
            [.modificationDate: fixture.run.startedAt.addingTimeInterval(-30)],
            ofItemAtPath: stale
        )

        let files = TaskOutputDiscovery.files(for: fixture.task, run: fixture.run)

        #expect(!files.contains { $0.path == stale })
    }

    @Test("run file changes ignore workspace runtime diagnostics")
    func runFileChangesIgnoreWorkspaceRuntimeDiagnostics() throws {
        let fixture = try makeFixture(goal: "Create ./summary.md")
        defer { try? FileManager.default.removeItem(atPath: fixture.root) }

        let cacheURL = URL(fileURLWithPath: fixture.root)
            .appendingPathComponent("cache", isDirectory: true)
            .appendingPathComponent("projects.json")
        try FileManager.default.createDirectory(at: cacheURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "{}".write(to: cacheURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes(
            [.modificationDate: fixture.run.startedAt.addingTimeInterval(-30)],
            ofItemAtPath: cacheURL.path
        )
        fixture.run.appendFileChange(StoredFileChange(
            path: cacheURL.path,
            changeType: StoredFileChangeKind.write.rawValue,
            content: "{}",
            oldString: nil,
            newString: nil,
            timestamp: fixture.run.startedAt.addingTimeInterval(5)
        ))

        let summary = try writeWorkspaceFile("summary.md", contents: "# Summary\n", fixture: fixture)
        fixture.run.appendFileChange(StoredFileChange(
            path: summary,
            changeType: StoredFileChangeKind.write.rawValue,
            content: "# Summary\n",
            oldString: nil,
            newString: nil,
            timestamp: fixture.run.startedAt.addingTimeInterval(5)
        ))

        let files = TaskOutputDiscovery.files(for: fixture.task, run: fixture.run)

        #expect(files.contains { $0.path == summary && $0.relativePath == "summary.md" })
        #expect(!files.contains { $0.path == cacheURL.path || $0.relativePath == "cache/projects.json" })
    }

    @Test("workspace scan ignores runtime diagnostics")
    func workspaceScanIgnoresRuntimeDiagnostics() throws {
        let fixture = try makeFixture(goal: "Create ./report.md")
        defer { try? FileManager.default.removeItem(atPath: fixture.root) }

        let cacheURL = URL(fileURLWithPath: fixture.root)
            .appendingPathComponent("cache", isDirectory: true)
            .appendingPathComponent("projects.json")
        try FileManager.default.createDirectory(at: cacheURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "{}".write(to: cacheURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes(
            [.modificationDate: fixture.run.startedAt.addingTimeInterval(5)],
            ofItemAtPath: cacheURL.path
        )

        let report = try writeWorkspaceFile("report.md", contents: "# Report\n", fixture: fixture)
        let files = TaskOutputWorkspaceDiscovery.filesChangedDuringRun(
            workspacePath: fixture.root,
            taskFolder: TaskWorkspaceAccess(task: fixture.task).taskFolder,
            run: fixture.run
        )

        #expect(files.map(\.path) == [report])
    }

    @Test("task-folder scan ignores runtime and job diagnostics")
    func taskFolderScanIgnoresRuntimeAndJobDiagnostics() throws {
        let fixture = try makeFixture(goal: "Create task docs")
        defer { try? FileManager.default.removeItem(atPath: fixture.root) }

        let taskFolder = try TaskWorkspaceAccess(task: fixture.task).ensureTaskFolder()
        let folderURL = URL(fileURLWithPath: taskFolder, isDirectory: true)
        let deliverables = ["plan.md", "guidelines.md", "status_report.md", "pr_review_analysis.md", "pr_description.md"]
        for name in deliverables {
            try "# \(name)".write(to: folderURL.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }

        let runtimeConfig = folderURL.appendingPathComponent(".runtime/docker-client/client-1/config.json")
        let jobFolder = folderURL.appendingPathComponent("jobs/job-1", isDirectory: true)
        try FileManager.default.createDirectory(at: runtimeConfig.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: jobFolder, withIntermediateDirectories: true)
        try "{}".write(to: runtimeConfig, atomically: true, encoding: .utf8)
        for name in ["command.sh", "heartbeat.json", "job.json", "pid", "result.json", "stdout.log", "stderr.log", "timeout"] {
            try "diagnostic".write(to: jobFolder.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }

        let files = TaskOutputDiscovery.files(for: fixture.task)
        let relativePaths = Set(files.map(\.relativePath))

        for name in deliverables {
            #expect(relativePaths.contains(name))
        }
        #expect(!relativePaths.contains(".runtime/docker-client/client-1/config.json"))
        #expect(!relativePaths.contains("jobs/job-1/command.sh"))
        #expect(!relativePaths.contains("jobs/job-1/stdout.log"))
    }

    @Test("workspace scan includes artifacts at shared depth boundary")
    func workspaceScanIncludesArtifactsAtSharedDepthBoundary() throws {
        let fixture = try makeFixture(goal: "Create ./a/b/c/d/e.txt")
        defer { try? FileManager.default.removeItem(atPath: fixture.root) }

        let relativePath = "a/b/c/d/e.txt"
        let artifactPath = (fixture.root as NSString).appendingPathComponent(relativePath)
        try FileManager.default.createDirectory(
            at: URL(fileURLWithPath: artifactPath).deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try "depth boundary\n".write(toFile: artifactPath, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes(
            [.modificationDate: fixture.run.startedAt.addingTimeInterval(5)],
            ofItemAtPath: artifactPath
        )

        let files = TaskOutputWorkspaceDiscovery.filesChangedDuringRun(
            workspacePath: fixture.root,
            taskFolder: TaskWorkspaceAccess(task: fixture.task).taskFolder,
            run: fixture.run
        )

        #expect(files.contains { $0.path == artifactPath && $0.relativePath == relativePath })
    }

    @Test("deliverable verification finds unrecorded workspace-root required file")
    func deliverableVerificationFindsUnrecordedWorkspaceRootRequiredFile() async throws {
        let fixture = try makeFixture(goal: """
        Create these deliverables in the current working directory:
        - ./regex.js
        - ./test.js
        - ./test_results.txt
        """)
        defer { try? FileManager.default.removeItem(atPath: fixture.root) }

        let regex = try writeWorkspaceFile("regex.js", contents: "export function extractEmails() { return [] }\n", fixture: fixture)
        let test = try writeWorkspaceFile("test.js", contents: "console.log('ok')\n", fixture: fixture)
        _ = try writeWorkspaceFile("test_results.txt", contents: "8 passed, 0 failed\n", fixture: fixture)

        for path in [regex, test] {
            fixture.run.appendFileChange(StoredFileChange(
                path: path,
                changeType: StoredFileChangeKind.write.rawValue,
                content: try String(contentsOfFile: path, encoding: .utf8),
                oldString: nil,
                newString: nil,
                timestamp: fixture.run.startedAt.addingTimeInterval(5)
            ))
        }

        let result = await TaskDeliverableVerificationService.evaluate(
            task: fixture.task,
            run: fixture.run,
            environment: .init(checkJavaScriptSyntax: { _, _, _ in .passed })
        )

        #expect(result.canComplete)
        #expect(result.checks.contains { check in
            check.id == "artifact.required_files" && check.status == .passed
        })
        #expect(result.evidencePaths.contains { $0.hasSuffix("test_results.txt") })
    }

    @Test("Files Git wrote while preparing a task's worktree are not the run's artifacts")
    func preparedWorktreeCheckoutIsNotTheRunsOutput() async throws {
        let prepared = try await makePreparedWorktree()
        defer { prepared.fixture.cleanUp() }
        let (task, worktree, preparedAt) = (prepared.task, prepared.worktree, prepared.preparedAt)
        // As measured in real tasks: Git writes the last file moments before
        // the preparation is recorded, and the run starts about a second later.
        let checkedOut = worktree.appendingPathComponent("Sources/file.txt")
        try setModified(checkedOut, to: preparedAt.addingTimeInterval(-0.25))
        let run = try addRun(to: task, startedAt: preparedAt.addingTimeInterval(1.2))

        #expect(TaskOutputDiscovery.files(for: task, run: run, workspacePath: worktree.path).isEmpty)
        #expect(TaskInferredValidationService.suggestion(for: task, workspacePath: worktree.path) == nil,
                "a run that wrote nothing has nothing to verify")
        // The same worktree through a linked parent, as `/var` is.
        let link = prepared.fixture.root.appendingPathComponent("Link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: worktree.deletingLastPathComponent())
        let alias = link.appendingPathComponent(worktree.lastPathComponent).path
        #expect(TaskOutputDiscovery.files(for: task, run: run, workspacePath: alias).isEmpty)

        // The agent's own work in that worktree still counts, new or edited.
        let created = worktree.appendingPathComponent("report.md")
        try "# Report\n".write(to: created, atomically: true, encoding: .utf8)
        try setModified(created, to: run.startedAt.addingTimeInterval(3))
        try setModified(checkedOut, to: run.startedAt.addingTimeInterval(4))

        for path in [worktree.path, alias] {
            let files = TaskOutputDiscovery.files(for: task, run: run, workspacePath: path)
            #expect(Set(files.map(\.relativePath)) == ["report.md", "Sources/file.txt"], "through \(path)")
        }
    }

    @Test("A worktree recorded after a run started does not hide what that run wrote")
    func laterWorktreeRecordKeepsEarlierRunOutput() async throws {
        let prepared = try await makePreparedWorktree()
        defer { prepared.fixture.cleanUp() }
        let (task, worktree, preparedAt) = (prepared.task, prepared.worktree, prepared.preparedAt)
        let run = try addRun(to: task, startedAt: preparedAt.addingTimeInterval(10))
        // A task that inherits a worktree gets a copy of the record, dated
        // when it was copied.
        let record = try #require(TaskWorktreeBinding.eventForInheritance(from: task))
        let copy = TaskWorktreeBinding.copy(record, to: task)
        copy.timestamp = run.startedAt.addingTimeInterval(20)
        task.modelContext?.insert(copy)
        let report = worktree.appendingPathComponent("report.md")
        try "# Report\n".write(to: report, atomically: true, encoding: .utf8)
        try setModified(report, to: run.startedAt.addingTimeInterval(5))

        let files = TaskOutputDiscovery.files(for: task, run: run, workspacePath: worktree.path)
        #expect(files.contains { $0.relativePath == "report.md" })
    }

    @Test("A later turn in a prepared worktree keeps the margin for coarse file dates")
    func laterTurnKeepsTheDateMargin() async throws {
        let prepared = try await makePreparedWorktree()
        defer { prepared.fixture.cleanUp() }
        let (task, worktree, preparedAt) = (prepared.task, prepared.worktree, prepared.preparedAt)
        let run = try addRun(to: task, startedAt: preparedAt.addingTimeInterval(60))
        let file = worktree.appendingPathComponent("Sources/file.txt")
        try setModified(file, to: run.startedAt.addingTimeInterval(-1))

        let files = TaskOutputDiscovery.files(for: task, run: run, workspacePath: worktree.path)
        #expect(files.map(\.relativePath) == ["Sources/file.txt"])
    }

    @Test("A task restored from the workspace mirror, which keeps whole seconds, does not claim its checkout")
    func restoredTaskDoesNotClaimItsCheckout() async throws {
        let prepared = try await makePreparedWorktree()
        defer { prepared.fixture.cleanUp() }
        let (task, worktree) = (prepared.task, prepared.worktree)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        func restored(_ date: Date) throws -> Date {
            try #require(try decoder.decode([Date].self, from: encoder.encode([date])).first)
        }
        let second = Date(timeIntervalSinceReferenceDate: prepared.preparedAt.timeIntervalSinceReferenceDate.rounded(.down) - 10)
        let checkedOut = worktree.appendingPathComponent("Sources/file.txt")
        try setModified(checkedOut, to: second.addingTimeInterval(0.65))
        let record = try #require(TaskWorktreeBinding.eventForInheritance(from: task))
        record.timestamp = try restored(second.addingTimeInterval(0.9))
        #expect(record.timestamp == second, "the mirror drops the fraction")
        let run = try addRun(to: task, startedAt: restored(second.addingTimeInterval(2.1)))

        #expect(TaskOutputDiscovery.files(for: task, run: run, workspacePath: worktree.path).isEmpty)

        try setModified(checkedOut, to: run.startedAt.addingTimeInterval(3))
        let files = TaskOutputDiscovery.files(for: task, run: run, workspacePath: worktree.path)
        #expect(files.map(\.relativePath) == ["Sources/file.txt"])
    }

    /// A task with a worktree ASTRA really prepared, and when that was
    /// recorded.
    private func makePreparedWorktree() async throws -> (
        fixture: NewTaskWorktreeFixture, container: ModelContainer, task: AgentTask, worktree: URL, preparedAt: Date
    ) {
        let fixture = try NewTaskWorktreeFixture()
        let repository = try fixture.repository("App")
        let container = try NewTaskWorktreeFixture.container()
        let context = container.mainContext
        let workspace = Workspace(name: "App", primaryPath: repository.path)
        context.insert(workspace)
        let task = AgentTask(title: "Look", goal: "Look at the project", workspace: workspace)
        try await TaskWorktreeService.prepare(
            task: task, request: TaskWorktreeRequest(repositoryPath: repository.path, base: .currentBranch),
            modelContext: context, resourceQueue: fixture.resourceQueue,
            worktreesRoot: fixture.worktrees.path, ownership: fixture.ownership
        )
        let worktree = URL(fileURLWithPath: try #require(task.executionRootPath), isDirectory: true)
        let record = try #require(TaskWorktreeBinding.eventForInheritance(from: task))
        return (fixture, container, task, worktree, record.timestamp)
    }

    private func addRun(to task: AgentTask, startedAt: Date) throws -> TaskRun {
        let run = TaskRun(task: task)
        run.startedAt = startedAt
        run.completedAt = startedAt.addingTimeInterval(30)
        run.status = .completed
        try #require(task.modelContext).insert(run)
        return run
    }

    private func setModified(_ url: URL, to date: Date) throws {
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
    }

    private func writeWorkspaceFile(
        _ name: String,
        contents: String,
        fixture: (
            root: String,
            container: ModelContainer,
            task: AgentTask,
            run: TaskRun
        )
    ) throws -> String {
        let path = (fixture.root as NSString).appendingPathComponent(name)
        try contents.write(toFile: path, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes(
            [.modificationDate: fixture.run.startedAt.addingTimeInterval(5)],
            ofItemAtPath: path
        )
        return path
    }

    private func makeFixture(goal: String) throws -> (
        root: String,
        container: ModelContainer,
        task: AgentTask,
        run: TaskRun
    ) {
        let root = try temporaryRoot()
        let container = try makeTaskOutputDiscoveryContainer()
        let context = ModelContext(container)
        let workspace = Workspace(name: "Task Output Discovery", primaryPath: root)
        let task = AgentTask(title: "Task Output Discovery", goal: goal, workspace: workspace)
        let run = TaskRun(task: task)
        run.startedAt = Date().addingTimeInterval(-60)
        run.completedAt = Date().addingTimeInterval(-5)
        run.status = .completed
        run.stopReason = "completed"
        context.insert(workspace)
        context.insert(task)
        context.insert(run)
        _ = try TaskWorkspaceAccess(task: task).ensureTaskFolder()
        return (root, container, task, run)
    }

    private func temporaryRoot() throws -> String {
        let url = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("astra-task-output-discovery-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url.path
    }
}
