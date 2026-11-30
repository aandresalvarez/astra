import Foundation
import SwiftData
import Testing
import ASTRACore
import ASTRALogging
import ASTRAModels
@testable import ASTRA
@testable import ASTRAPersistence

// A turn's resource lease records its lock events in one save per stretch
// instead of one save per event: attaching an event to a task loads its whole
// history, and every save unloads it again, so on a task with 76,000 events
// each lock event cost the main thread about a second. These pin that only
// when the events are saved changed: the durable events, the launch copy, and
// everything the model receives, for every runtime and across a runtime
// switch, are the same as when each event was saved on its own.
@Suite("Send lock events keep what the model receives", .serialized)
@MainActor
struct TaskSendLockEventEquivalenceTests {
    private static let runtimes: [AgentRuntimeID] = [
        .claudeCode, .codexCLI, .copilotCLI, .antigravityCLI, .cursorCLI, .openCodeCLI
    ]
    private static let base = Date(timeIntervalSince1970: 1_800_000_000)

    private struct Fixture {
        let container: ModelContainer
        let context: ModelContext
        let task: AgentTask
    }

    private static func id(_ number: Int) -> UUID {
        UUID(uuidString: String(format: "00000000-0000-4000-8000-%012d", number))!
    }

    /// The same history, with the same IDs and times, in a store of its own:
    /// requests, replies, a finished Claude Code run that left a handoff, an
    /// artifact, and a follow-up waiting. Any other runtime is the turn after
    /// a switch.
    private func makeFixture(root: String) throws -> Fixture {
        let container = try ModelContainer(for: ASTRASchema.current, migrationPlan: ASTRAMigrationPlan.self,
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true)])
        let context = ModelContext(container)
        context.autosaveEnabled = false
        let workspace = Workspace(name: "Send equivalence", primaryPath: root)
        workspace.id = Self.id(1)
        let task = AgentTask(title: "Long analysis", goal: "Analyse the benchmark runs", workspace: workspace)
        task.id = Self.id(2)
        task.createdAt = Self.base
        task.updatedAt = Self.base
        task.runtimeID = AgentRuntimeID.claudeCode.rawValue
        context.insert(workspace)
        context.insert(task)

        let run = TaskRun(task: task)
        run.id = Self.id(3)
        run.startedAt = Self.base.addingTimeInterval(20)
        run.completedAt = Self.base.addingTimeInterval(80)
        run.runtimeID = AgentRuntimeID.claudeCode.rawValue
        run.status = .completed
        run.setOutput("Compared the two benchmark runs and wrote report.md.")
        context.insert(run)

        let report = (root as NSString).appendingPathComponent("report.md")
        try "# Report".write(toFile: report, atomically: true, encoding: .utf8)
        let artifact = Artifact(task: task, type: "markdown", path: report)
        artifact.id = Self.id(4)
        artifact.createdAt = Self.base.addingTimeInterval(70)
        context.insert(artifact)

        let handoff = TaskWorkerHandoffPayload(
            version: 1, runID: run.id, taskStatus: "pending_user", runStatus: "completed",
            completedWork: ["Compared the two benchmark runs"], unfinishedWork: ["Summarise the findings"],
            commands: [], filesChanged: [report], artifactsCreated: [report], validationEvidence: [],
            blockers: [], risks: [], suggestedNextAction: "Write the summary", createdAt: "2027-01-15T08:01:20Z")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let handoffJSON = String(decoding: try encoder.encode(handoff), as: UTF8.self)
        let history: [(String, String, TaskRun?)] = [
            ("user.message", "Analyse the benchmark runs", nil),
            ("agent.response", "Starting with the first run.", run),
            (TaskHandoffEventTypes.created, handoffJSON, run),
            ("agent.response", "Both runs compared; report.md is ready.", run),
            ("user.message", "Now write the summary", nil)
        ]
        for (index, entry) in history.enumerated() {
            let event = TaskEvent(task: task, type: entry.0, payload: entry.1, run: entry.2)
            event.id = Self.id(10 + index)
            event.timestamp = Self.base.addingTimeInterval(Double(10 + index * 20))
            context.insert(event)
        }
        try context.save()
        return Fixture(container: container, context: context, task: task)
    }

    private func claims(for task: AgentTask) -> [TaskResourceLockClaim] {
        ["workspace", "task-folder", "data"].map {
            TaskResourceLockClaim(taskID: task.id, resourceKey: "\($0):\(task.id.uuidString)", accessMode: .write,
                runMode: "task")
        }
    }

    /// The lease as it was recorded before: each event inserted and saved on
    /// its own, the last release exporting.
    private func recordEachEventOnItsOwn(_ claims: [TaskResourceLockClaim], fixture: Fixture) {
        let steps: [(String, AuditEvent, String)] = [
            (TaskResourceLockEventTypes.requested, .resourceLockRequested, "requested"),
            (TaskResourceLockEventTypes.acquired, .resourceLockAcquired, "acquired"),
            (TaskResourceLockEventTypes.released, .resourceLockReleased, "released")
        ]
        for (stepIndex, step) in steps.enumerated() {
            for (index, claim) in claims.enumerated() {
                TaskResourceLockEventRecorder.record(
                    type: step.0, auditEvent: step.1, task: fixture.task, claim: claim, status: step.2,
                    modelContext: fixture.context, activeClaims: stepIndex == 1 ? claims : [],
                    autoExport: stepIndex == 2 && index == claims.count - 1
                )
            }
        }
    }

    private func countingSaves(of context: ModelContext, _ body: () async throws -> Void) async rethrows -> Int {
        var saves = 0
        let observer = NotificationCenter.default.addObserver(forName: ModelContext.didSave, object: context, queue: nil) { _ in
            saves += 1
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        try await body()
        return saves
    }

    private func durableEvents(_ task: AgentTask) -> [String] {
        task.events.sorted { $0.timestamp == $1.timestamp ? $0.id.uuidString < $1.id.uuidString : $0.timestamp < $1.timestamp }
            .map { "\($0.type)|\($0.category)|\($0.run?.id.uuidString ?? "-")|\($0.payload)" }
    }

    private func launchCopy(_ task: AgentTask) -> [String] {
        let copy = DetachedLaunchProjection(AgentTaskLaunchSnapshot(task: task), from: task).task
        return durableEvents(copy) + copy.runs.map { "run|\($0.id)" } + copy.artifacts.map { "artifact|\($0.id)|\($0.path)" }
    }

    /// The capsule and both prompt forms the runtime would be sent, built
    /// from a fresh task folder so neither store sees the other's state file.
    private func modelInputs(_ fixture: Fixture, runtime: AgentRuntimeID) throws -> [String] {
        let folder = TaskWorkspaceAccess(task: fixture.task).taskFolder
        try? FileManager.default.removeItem(atPath: folder)
        fixture.task.runtimeID = runtime.rawValue
        let capsule = TaskContextStateManager.refreshedPromptContext(for: fixture.task) ?? ""
        let state = try #require(TaskContextStateManager.load(taskFolder: folder))
        #expect(state.latestHandoff?.suggestedNextAction == "Write the summary")
        let projection = DetachedLaunchProjection(AgentTaskLaunchSnapshot(task: fixture.task), from: fixture.task)
        let followUp = AgentPromptBuilder.buildFreshFollowUpPrompt(message: "Now write the summary", task: projection.task)
        let initial = AgentPromptBuilder.buildPrompt(for: projection.task)
        try? FileManager.default.removeItem(atPath: folder)
        return [capsule, followUp, initial]
    }

    @Test("Grouped lock saves write the same events and send every runtime the same prompt and capsule")
    func groupedLockSavesChangeOnlyWhenEventsAreSaved() async throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("astra-send-equivalence-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: root) }

        // The queue's own lease first: its claims carry the lease ID the
        // events record, and the per-event lease reuses them.
        let grouped = try makeFixture(root: root)
        let queue = TaskQueue(poolSize: 1)
        var leased: [TaskResourceLockClaim] = []
        let groupedSaves = try await countingSaves(of: grouped.context) {
            // Bounded: a wait that never admits fails here instead of hanging the suite.
            var attempts = 0
            leased = try #require(await queue.waitForResourceLocks(
                task: grouped.task, claims: claims(for: grouped.task), modelContext: grouped.context,
                shouldAbort: { attempts += 1; return attempts > 40 }))
            queue.releaseResourceLocks(leased, task: grouped.task, modelContext: grouped.context)
        }
        let eachOnItsOwn = try makeFixture(root: root)
        let eachSaves = await countingSaves(of: eachOnItsOwn.context) {
            recordEachEventOnItsOwn(leased, fixture: eachOnItsOwn)
        }

        #expect(eachSaves == 9)
        #expect(groupedSaves == 2)
        let events = durableEvents(grouped.task)
        #expect(events.filter { $0.hasPrefix("resource.lock.") }.map { $0.components(separatedBy: "|").first ?? "" } == [
            "resource.lock.requested", "resource.lock.requested", "resource.lock.requested",
            "resource.lock.acquired", "resource.lock.acquired", "resource.lock.acquired",
            "resource.lock.released", "resource.lock.released", "resource.lock.released"
        ])
        #expect(events == durableEvents(eachOnItsOwn.task))
        #expect(launchCopy(grouped.task) == launchCopy(eachOnItsOwn.task))

        for runtime in Self.runtimes {
            let groupedInputs = try modelInputs(grouped, runtime: runtime)
            let eachInputs = try modelInputs(eachOnItsOwn, runtime: runtime)
            #expect(groupedInputs == eachInputs, "\(runtime.rawValue)")
            #expect(groupedInputs.allSatisfy { !$0.isEmpty }, "\(runtime.rawValue)")
        }
    }

    @Test("A wait that ends before any attempt still saves its requests")
    func requestsAreSavedWhenTheWaitEndsEarly() async throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("astra-send-equivalence-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: root) }
        let fixture = try makeFixture(root: root)
        let queue = TaskQueue(poolSize: 1)
        var result: [TaskResourceLockClaim]?
        let saves = await countingSaves(of: fixture.context) {
            var asked = false
            result = await queue.waitForResourceLocks(task: fixture.task, claims: claims(for: fixture.task),
                modelContext: fixture.context, shouldAbort: { defer { asked = true }; return asked })
        }
        #expect(result == nil)
        #expect(saves == 1)
        #expect(!fixture.context.hasChanges)
        #expect(durableEvents(fixture.task).filter { $0.hasPrefix("resource.lock.requested") }.count == 3)
    }
}
