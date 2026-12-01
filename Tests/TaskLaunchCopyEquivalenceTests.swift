import Foundation
import SwiftData
import Testing
import ASTRACore
import ASTRAModels
@testable import ASTRA
@testable import ASTRAPersistence

// A launch copy leaves out the three records a run streams for the transcript
// (a tool call, its output, the model's reasoning): on a task with 76,000
// events they are more than half of the rows and most of the text a send
// copies on the main thread. These pin that nothing a launch reads comes from
// them: a copy without them and a copy of the whole history give every
// runtime the same capsule, the same saved context state and the same
// prompts, on the first copy and on the copy the run executes with.
@Suite("A launch copy without stream records sends the model the same", .serialized)
@MainActor
struct TaskLaunchCopyEquivalenceTests {
    private static let runtimes: [AgentRuntimeID] = [
        .claudeCode, .codexCLI, .copilotCLI, .antigravityCLI, .cursorCLI, .openCodeCLI
    ]
    private static let base = Date(timeIntervalSince1970: 1_800_000_000)
    private static let followUp = "Now write the summary"

    private struct Fixture {
        let container: ModelContainer
        let context: ModelContext
        let task: AgentTask
    }

    private struct Entry {
        let type: String
        let payload: String
        let run: TaskRun?
    }

    private static func id(_ number: Int) -> UUID {
        UUID(uuidString: String(format: "00000000-0000-4000-8000-%012d", number))!
    }

    private func makeRoot() throws -> String {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("astra-launch-copy-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        return root
    }

    private func makeRun(_ number: Int, task: AgentTask, start: TimeInterval, output: String) -> TaskRun {
        let run = TaskRun(task: task)
        run.id = Self.id(number)
        run.startedAt = Self.base.addingTimeInterval(start)
        run.completedAt = Self.base.addingTimeInterval(start + 60)
        run.runtimeID = AgentRuntimeID.claudeCode.rawValue
        run.status = .completed
        run.setOutput(output)
        return run
    }

    /// Two finished runs with their requests, replies, token stats, an old
    /// approval, a handoff, a report saved twice, and stream records before,
    /// between and after everything else, so the first and the latest event
    /// of the task and of each run are stream records.
    private func makeFixture(root: String) throws -> Fixture {
        let container = try ModelContainer(for: ASTRASchema.current, migrationPlan: ASTRAMigrationPlan.self,
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true)])
        let context = ModelContext(container)
        context.autosaveEnabled = false
        let workspace = Workspace(name: "Launch copy", primaryPath: root)
        workspace.id = Self.id(1)
        let task = AgentTask(title: "Long analysis", goal: "Analyse the benchmark runs", workspace: workspace)
        task.id = Self.id(2)
        task.createdAt = Self.base
        task.updatedAt = Self.base
        task.runtimeID = AgentRuntimeID.claudeCode.rawValue
        context.insert(workspace)
        context.insert(task)

        let first = makeRun(3, task: task, start: 20, output: "Compared the two benchmark runs and wrote report.md.")
        let second = makeRun(4, task: task, start: 400, output: "Added the latency table to report.md.")
        context.insert(first)
        context.insert(second)

        let report = (root as NSString).appendingPathComponent("report.md")
        try "# Report".write(toFile: report, atomically: true, encoding: .utf8)
        let versions: [(Int, TimeInterval)] = [(1, 70), (2, 450)]
        for (version, offset) in versions {
            let artifact = Artifact(task: task, type: "markdown", path: report, content: "# Report v\(version)", version: version)
            artifact.id = Self.id(4 + version)
            artifact.createdAt = Self.base.addingTimeInterval(offset)
            context.insert(artifact)
        }

        let handoff = TaskWorkerHandoffPayload(
            version: 1, runID: second.id, taskStatus: "pending_user", runStatus: "completed",
            completedWork: ["Compared the two benchmark runs"], unfinishedWork: ["Summarise the findings"],
            commands: [], filesChanged: [report], artifactsCreated: [report], validationEvidence: [],
            blockers: [], risks: [], suggestedNextAction: "Write the summary", createdAt: "2027-01-15T08:01:20Z")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let handoffJSON = String(decoding: try encoder.encode(handoff), as: UTF8.self)

        let toolUse = DetachedLaunchHistory.toolUse
        let toolResult = DetachedLaunchHistory.toolResult
        let thinking = DetachedLaunchHistory.thinking
        var history: [Entry] = []
        history.append(Entry(type: thinking, payload: "The user wants the two runs compared.", run: first))
        history.append(Entry(type: "user.message", payload: "Analyse the benchmark runs", run: nil))
        history.append(Entry(type: toolUse, payload: "Read: bench/run-a.json", run: first))
        history.append(Entry(type: toolResult, payload: "{\"p50\": 41, \"p99\": 180}", run: first))
        history.append(Entry(type: "agent.response", payload: "Starting with the first run.", run: first))
        history.append(Entry(type: toolUse, payload: "Write: report.md", run: first))
        history.append(Entry(type: toolResult, payload: "Wrote report.md", run: first))
        history.append(Entry(type: "tool.result.failed", payload: "bench/run-c.json: no such file", run: first))
        history.append(Entry(type: "task.stats", payload: "estimated tokens: 1200", run: first))
        history.append(Entry(type: "agent.response", payload: "Both runs compared; report.md is ready.", run: first))
        history.append(Entry(type: thinking, payload: "The report is complete.", run: first))
        history.append(Entry(type: TaskEventTypes.Task.approved.rawValue, payload: "Approved", run: nil))
        history.append(Entry(type: "user.message", payload: "Always give latencies in milliseconds", run: nil))
        history.append(Entry(type: thinking, payload: "Add the latency table next.", run: second))
        history.append(Entry(type: toolUse, payload: "Edit: report.md", run: second))
        history.append(Entry(type: toolResult, payload: "Edited report.md", run: second))
        history.append(Entry(type: "agent.response", payload: "The latency table is in report.md.", run: second))
        history.append(Entry(type: "task.stats", payload: "estimated tokens: 800", run: second))
        history.append(Entry(type: TaskHandoffEventTypes.created, payload: handoffJSON, run: second))
        history.append(Entry(type: toolResult, payload: "Flushed.", run: second))
        history.append(Entry(type: "user.message", payload: Self.followUp, run: nil))
        history.append(Entry(type: thinking, payload: "A late stream record.", run: nil))
        for (index, entry) in history.enumerated() {
            let event = TaskEvent(task: task, type: entry.type, payload: entry.payload, run: entry.run)
            event.id = Self.id(100 + index)
            let offset = TimeInterval(10 + index * 20)
            event.timestamp = Self.base.addingTimeInterval(offset)
            context.insert(event)
        }
        try context.save()
        return Fixture(container: container, context: context, task: task)
    }

    private func described(_ task: AgentTask) -> [String] {
        let events = task.events
            .sorted { $0.timestamp == $1.timestamp ? $0.id.uuidString < $1.id.uuidString : $0.timestamp < $1.timestamp }
            .map { "\($0.id)|\($0.type)|\($0.category)|\($0.run?.id.uuidString ?? "-")|\($0.payload)" }
        let runs = task.runs.map { "run|\($0.id)|\($0.output)" }.sorted()
        let artifacts = task.artifacts.map { "artifact|\($0.id)|\($0.path)|\($0.version)|\($0.content ?? "-")" }.sorted()
        return events + runs + artifacts
    }

    private func copy(_ task: AgentTask, _ history: DetachedLaunchHistory) -> DetachedLaunchProjection {
        DetachedLaunchProjection(AgentTaskLaunchSnapshot(task: task), from: task, history: history)
    }

    /// A projection empties its copy when it is released, so read the copy
    /// while its owner is still held.
    private func describedCopy(of task: AgentTask, _ history: DetachedLaunchHistory) -> [String] {
        let projection = copy(task, history)
        return withExtendedLifetime(projection) { described(projection.task) }
    }

    private func copiedEventIDs(of task: AgentTask, _ history: DetachedLaunchHistory) -> [UUID] {
        let projection = copy(task, history)
        return withExtendedLifetime(projection) { projection.task.events.map(\.id) }
    }

    private func savedState(taskFolder: String) throws -> String {
        var state = try #require(TaskContextStateManager.load(taskFolder: taskFolder))
        // The time of this refresh, not something read from the history.
        state.updatedAt = ""
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return String(decoding: try encoder.encode(state), as: UTF8.self)
    }

    /// What a runtime is sent, built the way a launch builds it: a copy of
    /// the saved task, then the copy of that copy the run executes with, and
    /// the capsule refreshed from the copy into a task folder of its own.
    private func modelInputs(_ fixture: Fixture, runtime: AgentRuntimeID,
                             history: DetachedLaunchHistory) throws -> [String] {
        let folder = TaskWorkspaceAccess(task: fixture.task).taskFolder
        try? FileManager.default.removeItem(atPath: folder)
        defer { try? FileManager.default.removeItem(atPath: folder) }
        fixture.task.runtimeID = runtime.rawValue
        let launch = copy(fixture.task, history)
        let execution = copy(launch.task, history)
        var inputs: [String] = []
        inputs.append(TaskContextStateManager.refreshedPromptContext(for: execution.task, followUpMessage: Self.followUp) ?? "")
        inputs.append(try savedState(taskFolder: folder))
        inputs.append(AgentPromptBuilder.buildFreshFollowUpPrompt(message: Self.followUp, task: execution.task))
        inputs.append(AgentPromptBuilder.buildFreshFollowUpPrompt(
            message: Self.followUp, task: execution.task, usesNativeContinuation: true))
        inputs.append(AgentPromptBuilder.buildFollowUpMessage(message: Self.followUp, task: execution.task))
        inputs.append(AgentPromptBuilder.buildPrompt(for: execution.task))
        inputs.append(AgentPromptBuilder.buildPrompt(for: launch.task))
        return inputs
    }

    @Test("The copy keeps every event but the stream records, and so does a copy of it")
    func copyLeavesOutOnlyStreamRecords() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let fixture = try makeFixture(root: root)

        let whole = copy(fixture.task, .everything)
        let light = copy(fixture.task, .launchRules)
        let wholeLines = described(whole.task)
        let streamLines = wholeLines.filter { line in
            let fields = line.components(separatedBy: "|")
            return fields.count > 1 && DetachedLaunchHistory.isStreamRecord(fields[1])
        }
        #expect(streamLines.count == 11)
        #expect(described(light.task) == wholeLines.filter { !streamLines.contains($0) })
        #expect(light.task.events.count == 11)
        #expect(light.task.runs.count == 2)
        #expect(light.task.artifacts.count == 2)

        // The run executes with a copy of the copy, which has no store to ask.
        #expect(describedCopy(of: light.task, .launchRules) == described(light.task))
        #expect(describedCopy(of: whole.task, .launchRules) == described(light.task))
        #expect(describedCopy(of: whole.task, .everything) == wholeLines)
    }

    @Test("A request that is not saved yet is in the copy; an unsaved stream record is not")
    func pendingEventsFollowTheSameRule() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let fixture = try makeFixture(root: root)

        let request = TaskEvent(task: fixture.task, type: "user.message", payload: "One more thing")
        request.id = Self.id(900)
        fixture.context.insert(request)
        let record = TaskEvent(task: fixture.task, type: DetachedLaunchHistory.toolUse, payload: "Read: notes.md")
        record.id = Self.id(901)
        fixture.context.insert(record)
        #expect(fixture.context.hasChanges)

        let ids = Set(copiedEventIDs(of: fixture.task, .launchRules))
        #expect(ids.contains(request.id))
        #expect(!ids.contains(record.id))
        #expect(Set(copiedEventIDs(of: fixture.task, .everything)).isSuperset(of: [request.id, record.id]))
    }

    @Test("A task that was never saved is copied with its requests")
    func unsavedTaskKeepsItsEvents() throws {
        let container = try ModelContainer(for: ASTRASchema.current, migrationPlan: ASTRAMigrationPlan.self,
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true)])
        let context = ModelContext(container)
        context.autosaveEnabled = false
        let workspace = Workspace(name: "Unsaved", primaryPath: NSTemporaryDirectory())
        let task = AgentTask(title: "New", goal: "Start", workspace: workspace)
        context.insert(workspace)
        context.insert(task)
        let request = TaskEvent(task: task, type: "user.message", payload: "Start")
        context.insert(request)
        let record = TaskEvent(task: task, type: DetachedLaunchHistory.toolResult, payload: "output")
        context.insert(record)

        #expect(copiedEventIDs(of: task, .launchRules) == [request.id])
        #expect(Set(copiedEventIDs(of: task, .everything)) == [request.id, record.id])
    }

    @Test("Every runtime gets the same capsule, saved state and prompts from either copy")
    func everyRuntimeIsSentTheSame() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let fixture = try makeFixture(root: root)

        for runtime in Self.runtimes {
            let whole = try modelInputs(fixture, runtime: runtime, history: .everything)
            let light = try modelInputs(fixture, runtime: runtime, history: .launchRules)
            #expect(whole.count == light.count, "\(runtime.rawValue)")
            for (index, pair) in zip(whole, light).enumerated() {
                #expect(pair.0 == pair.1, "\(runtime.rawValue) input \(index)")
                #expect(!pair.0.isEmpty, "\(runtime.rawValue) input \(index)")
            }
            // The fixture reaches the rules that need old history.
            #expect(whole[1].contains("Analyse the benchmark runs"), "\(runtime.rawValue)")
            #expect(whole[1].contains("Write the summary"), "\(runtime.rawValue)")
        }
    }
}
