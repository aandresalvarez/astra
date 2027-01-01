import Testing
import AppKit
import SwiftUI
import ASTRAModels
@testable import ASTRA
import ASTRACore

// MARK: - TaskEvent

@Suite("TaskEvent")
struct TaskEventTests {

    @Test("Event stores type and payload")
    func eventCreation() {
        let task = makeTask()
        let event = TaskEvent(task: task, type: "agent.thinking", payload: "Let me think...")
        #expect(event.type == "agent.thinking")
        #expect(event.payload == "Let me think...")
        #expect(event.task === task)
    }

    @Test("Event with run association")
    func eventWithRun() {
        let task = makeTask()
        let run = TaskRun(task: task)
        let event = TaskEvent(task: task, type: "tool.use", payload: "Using Glob", run: run)
        #expect(event.run === run)
    }

    @Test("Event timestamp is set automatically")
    func eventTimestamp() {
        let before = Date()
        let task = makeTask()
        let event = TaskEvent(task: task, type: "test", payload: "")
        let after = Date()
        #expect(event.timestamp >= before)
        #expect(event.timestamp <= after)
    }
}

// MARK: - Sidebar grouping logic

@Suite("Sidebar task grouping")
struct SidebarGroupingTests {

    @Test("Tasks grouped by status correctly")
    func groupByStatus() {
        let tasks = [
            makeTask(title: "Running", status: .running),
            makeTask(title: "Queued 1", status: .queued),
            makeTask(title: "Queued 2", status: .queued),
            makeTask(title: "Done", status: .completed),
            makeTask(title: "Oops", status: .failed),
            makeTask(title: "Pending", status: .pendingUser),
        ]

        let running = tasks.filter { $0.status == .running || $0.status == .pendingUser }
        let queued = tasks.filter { $0.status == .queued }
        let completed = tasks.filter { $0.status == .completed }
        let failed = tasks.filter { [.failed, .cancelled, .budgetExceeded].contains($0.status) }

        #expect(running.count == 2)  // running + pendingUser
        #expect(queued.count == 2)
        #expect(completed.count == 1)
        #expect(failed.count == 1)
    }

    @Test("Empty groups produce no sections")
    func emptyGroups() {
        let tasks = [makeTask(status: .completed)]
        let running = tasks.filter { $0.status == .running || $0.status == .pendingUser }
        let queued = tasks.filter { $0.status == .queued }
        #expect(running.isEmpty)
        #expect(queued.isEmpty)
    }

    @Test("Sidebar task index invalidates when workspace relationship materializes")
    func sidebarTaskIndexInvalidatesWhenWorkspaceRelationshipChanges() {
        let workspace = makeWorkspace(name: "Bigquery Analyst")
        workspace.isStarred = true

        let task = makeTask(title: "List BigQuery dataset tables", status: .completed)
        let before = SidebarTaskIndexInvalidation.signature(for: [task])

        task.workspace = workspace
        let after = SidebarTaskIndexInvalidation.signature(for: [task])

        #expect(before != after)
    }

    @Test("Sidebar task index invalidates when a workspace is archived or gets another tile")
    func sidebarTaskIndexInvalidatesWithTheWorkspace() {
        let workspace = makeWorkspace(name: "Bigquery Analyst")
        let task = makeTask(title: "List BigQuery dataset tables", status: .completed, workspace: workspace)
        func signature() -> Int { SidebarTaskIndexInvalidation.signature(for: [task]) }
        let before = signature()
        workspace.archivedAt = Date()
        let archived = signature()
        #expect(archived != before)
        workspace.tileLetters = "ZZ"
        let lettered = signature()
        #expect(lettered != archived)
        workspace.tileColorName = "gray"
        #expect(signature() != lettered)
        (workspace.archivedAt, workspace.tileLetters, workspace.tileColorName) = (nil, nil, nil)
        #expect(signature() == before)
    }

    /// The signature never reads `goal`, in search or out of it. It used to
    /// hash it whenever a search was active, which on a real store meant
    /// hashing 10.83 MB of text per call — and the call sat on the keystroke
    /// path. `updatedAt` stands in for it: every writer of `goal` bumps it.
    @Test("Sidebar task index invalidation never hashes the goal text")
    func sidebarTaskIndexInvalidationIgnoresSearchableText() {
        let workspace = makeWorkspace(name: "Slow Workspace")
        let longGoal = String(repeating: "long goal text ", count: 20_000)
        let task = makeTask(
            title: "Original title",
            goal: longGoal,
            status: .completed,
            workspace: workspace
        )
        task.updatedAt = Date(timeIntervalSince1970: 400)

        let before = SidebarTaskIndexInvalidation.signature(for: [task])

        task.goal = String(repeating: "changed goal text ", count: 20_000)

        #expect(SidebarTaskIndexInvalidation.signature(for: [task]) == before)
    }

    /// A rename must reach the index by itself, not by way of `updatedAt`.
    ///
    /// `updatedAt` was the whole story while every rename bumped it, and the
    /// generated-title backfill is the writer that broke that: it restores the
    /// original timestamp on purpose so renaming a finished thread does not
    /// shove it back up the rail. With `title` unhashed the write was invisible
    /// to the signature, so a task whose new title matched the active query
    /// stayed hidden.
    @Test("A rename that preserves updatedAt still moves the signature")
    func sidebarTaskIndexInvalidationTracksSilentRenames() {
        let workspace = makeWorkspace(name: "Search Workspace")
        let task = makeTask(
            title: "Summarize report updates for the",
            goal: "Summarize report updates for the steering committee",
            status: .completed,
            workspace: workspace
        )
        let originalUpdatedAt = Date(timeIntervalSince1970: 400)
        task.updatedAt = originalUpdatedAt

        let before = SidebarTaskIndexInvalidation.signature(for: [task])

        // Exactly what `TaskLifecycleCoordinator.backfillGeneratedTitles` does:
        // a generated title, and the timestamp put back the way it was.
        task.title = "Steering committee report summary"
        task.updatedAt = originalUpdatedAt

        #expect(
            SidebarTaskIndexInvalidation.signature(for: [task]) != before,
            """
            A backfilled title moved nothing the sidebar can see, so \
            SidebarTaskStore republishes the same version and the index is \
            never rebuilt. A search for the new title finds nothing.
            """
        )
    }

    /// The terms used to be XOR-ed into one accumulator, which recorded each
    /// field's *parity* across the snapshot rather than which task held which
    /// value. Two pin writes coalesced into one snapshot cancelled exactly — and
    /// the pin writer restores `updatedAt` on purpose, so nothing else moved
    /// either.
    @Test("Two tasks swapping a boolean still moves the signature")
    func sidebarTaskIndexInvalidationCouplesFieldsToTheirTask() {
        let workspace = makeWorkspace(name: "Pinned Workspace")
        let pinned = makeTask(title: "Already pinned", status: .completed, workspace: workspace)
        let unpinned = makeTask(title: "Not pinned", status: .completed, workspace: workspace)
        let frozen = Date(timeIntervalSince1970: 400)
        pinned.updatedAt = frozen
        unpinned.updatedAt = frozen
        pinned.isPinned = true

        let before = SidebarTaskIndexInvalidation.signature(for: [pinned, unpinned])

        // Unpin one, pin the other, in the window before a single snapshot.
        pinned.isPinned = false
        pinned.updatedAt = frozen
        unpinned.isPinned = true
        unpinned.updatedAt = frozen

        #expect(
            SidebarTaskIndexInvalidation.signature(for: [pinned, unpinned]) != before,
            """
            The pinned count is unchanged, so a parity fingerprint says nothing \
            happened and the bar keeps both tasks in the wrong counts.
            """
        )
    }

    /// And the fingerprint still must not depend on the order the snapshot
    /// arrives in — the fix folds per-task hashes with `&+`, not by appending.
    @Test("The signature does not depend on snapshot order")
    func sidebarTaskIndexInvalidationIsOrderIndependent() {
        let workspace = makeWorkspace(name: "Ordering Workspace")
        let first = makeTask(title: "First", status: .completed, workspace: workspace)
        let second = makeTask(title: "Second", status: .running, workspace: workspace)

        #expect(
            SidebarTaskIndexInvalidation.signature(for: [first, second])
                == SidebarTaskIndexInvalidation.signature(for: [second, first])
        )
    }

    /// The ordinary rename path, which does bump `updatedAt`. Kept alongside
    /// the silent one so a future change cannot satisfy this suite by hashing
    /// only the timestamp again.
    @Test("A rename that bumps updatedAt moves the signature")
    func sidebarTaskIndexInvalidationTracksRenamesViaUpdatedAt() {
        let workspace = makeWorkspace(name: "Search Workspace")
        let task = makeTask(
            title: "Deploy report",
            goal: "Summarize report updates",
            status: .completed,
            workspace: workspace
        )
        task.updatedAt = Date(timeIntervalSince1970: 400)

        let before = SidebarTaskIndexInvalidation.signature(for: [task])

        // Exactly what renaming a task does.
        task.title = "Archive report"
        task.updatedAt = Date(timeIntervalSince1970: 401)

        #expect(SidebarTaskIndexInvalidation.signature(for: [task]) != before)
    }

    /// Two writes inside the same wall-clock second used to collapse to one
    /// signature, because the date terms were truncated to whole seconds.
    @Test("Sub-second updates move the signature")
    func sidebarTaskIndexInvalidationSeesSubSecondUpdates() {
        let task = makeTask(title: "Streaming", status: .running)
        task.updatedAt = Date(timeIntervalSince1970: 400)
        let before = SidebarTaskIndexInvalidation.signature(for: [task])

        task.updatedAt = Date(timeIntervalSince1970: 400.25)

        #expect(SidebarTaskIndexInvalidation.signature(for: [task]) != before)
    }

    @Test("TaskThreadSnapshotTrigger ignores unrelated task metadata updates")
    func taskThreadSnapshotTriggerIgnoresUpdatedAtOnlyChanges() {
        let task = makeTask(status: .running)
        let initial = TaskThreadSnapshotTrigger(task: task)

        task.updatedAt = Date(timeIntervalSince1970: 999)
        let afterMetadataUpdate = TaskThreadSnapshotTrigger(task: task)

        task.status = .completed
        let afterStatusUpdate = TaskThreadSnapshotTrigger(task: task)

        #expect(afterMetadataUpdate == initial)
        #expect(afterStatusUpdate != initial)
    }

    @Test("TaskThreadSnapshotTrigger coalesces small streaming text updates")
    func taskThreadSnapshotTriggerCoalescesSmallStreamingTextUpdates() {
        let task = makeTask(status: .running)
        let run = TaskRun(task: task)
        task.runs.append(run)
        run.setOutput("small chunk")
        task.events.append(TaskEvent(task: task, type: "agent.response", payload: "small chunk", run: run))
        let initial = TaskThreadSnapshotTrigger(task: task)

        run.appendOutput(" plus more")
        task.events.append(TaskEvent(task: task, type: "agent.response", payload: " plus more", run: run))
        let afterSmallTextUpdate = TaskThreadSnapshotTrigger(task: task)

        run.setOutput(String(repeating: "x", count: 1_025))
        let afterOutputBucketChange = TaskThreadSnapshotTrigger(task: task)

        #expect(afterSmallTextUpdate == initial)
        #expect(afterOutputBucketChange != initial)
    }
}

// MARK: - DiffsTabView logic

@Suite("Diffs tab logic")
struct DiffsTabTests {

    @Test("Latest run is most recent by startedAt")
    func latestRun() {
        let task = makeTask()
        let run1 = TaskRun(task: task)
        let run2 = TaskRun(task: task)
        // run2 is created after run1, so it's more recent
        let runs = [run1, run2]
        let latest = runs.sorted { $0.startedAt > $1.startedAt }.first
        #expect(latest === run2)
    }

    @Test("File changes from latest run")
    func fileChangesFromRun() {
        let task = makeTask()
        let run = TaskRun(task: task)
        let change = StoredFileChange(
            from: FileChange(path: "/tmp/a.swift", changeType: .write,
                             content: "hello", oldString: nil, newString: nil, timestamp: Date())
        )
        run.appendFileChange(change)

        let changes = run.fileChanges
        #expect(changes.count == 1)
        #expect(changes[0].path == "/tmp/a.swift")
    }
}

// MARK: - Prompt building logic

@Suite("Prompt building")
struct PromptBuildingTests {

    @Test("Basic prompt with goal only")
    func basicPrompt() {
        let task = makeTask(goal: "Fix the login bug")
        // Replicate buildPrompt logic
        let parts: [String] = ["Goal: \(task.goal)"]
        let prompt = parts.joined(separator: "\n\n")
        #expect(prompt == "Goal: Fix the login bug")
    }

    @Test("Prompt includes constraints")
    func promptWithConstraints() {
        let task = makeTask(goal: "Add feature")
        task.constraints = ["Don't break tests", "Keep backward compat"]
        var parts: [String] = ["Goal: \(task.goal)"]
        if !task.constraints.isEmpty {
            parts.append("Constraints:\n" + task.constraints.map { "- \($0)" }.joined(separator: "\n"))
        }
        let prompt = parts.joined(separator: "\n\n")
        #expect(prompt.contains("- Don't break tests"))
        #expect(prompt.contains("- Keep backward compat"))
    }

    @Test("Prompt includes acceptance criteria")
    func promptWithCriteria() {
        let task = makeTask(goal: "Refactor")
        task.acceptanceCriteria = ["Tests pass", "No regressions"]
        var parts: [String] = ["Goal: \(task.goal)"]
        if !task.acceptanceCriteria.isEmpty {
            parts.append("Acceptance Criteria:\n" + task.acceptanceCriteria.map { "- \($0)" }.joined(separator: "\n"))
        }
        let prompt = parts.joined(separator: "\n\n")
        #expect(prompt.contains("- Tests pass"))
        #expect(prompt.contains("- No regressions"))
    }

    @Test("Prompt includes file context")
    func promptWithFileContext() throws {
        let file = "/tmp/astra-prompt-test-\(UUID().uuidString.prefix(8)).txt"
        defer { try? FileManager.default.removeItem(atPath: file) }
        try "export const API_KEY = 'test';".write(toFile: file, atomically: true, encoding: .utf8)

        let task = makeTask(goal: "Update API")
        task.inputs = [file]

        var parts: [String] = ["Goal: \(task.goal)"]
        var contextParts: [String] = []
        for input in task.inputs {
            if input.hasPrefix("/"),
               let content = try? String(contentsOfFile: input, encoding: .utf8) {
                contextParts.append("File: \(input)\n```\n\(content)\n```")
            }
        }
        if !contextParts.isEmpty {
            parts.append("Context/Inputs:\n" + contextParts.joined(separator: "\n\n"))
        }
        let prompt = parts.joined(separator: "\n\n")
        #expect(prompt.contains("API_KEY"))
        #expect(prompt.contains("Context/Inputs:"))
    }
}

// MARK: - Enum coverage

@Suite("Enum completeness")
struct EnumTests {

    @Test("TaskStatus has all expected cases")
    func taskStatusCases() {
        let all = TaskStatus.allCases
        #expect(all.count == 8)
        #expect(all.contains(.draft))
        #expect(all.contains(.queued))
        #expect(all.contains(.running))
        #expect(all.contains(.pendingUser))
        #expect(all.contains(.completed))
        #expect(all.contains(.failed))
        #expect(all.contains(.cancelled))
        #expect(all.contains(.budgetExceeded))
    }

    @Test("IsolationStrategy has all expected cases")
    func isolationCases() {
        let all = IsolationStrategy.allCases
        #expect(all.count == 3)
        #expect(all.contains(.sameDirectory))
        #expect(all.contains(.gitBranch))
        #expect(all.contains(.copy))
    }

    @Test("ValidationStrategy has all expected cases")
    func validationCases() {
        let all = ValidationStrategy.allCases
        #expect(all.count == 3)
        #expect(all.contains(.manual))
        #expect(all.contains(.runTests))
        #expect(all.contains(.aiCheck))
    }

    @Test("RunStatus raw values")
    func runStatusRawValues() {
        #expect(RunStatus.running.rawValue == "running")
        #expect(RunStatus.completed.rawValue == "completed")
        #expect(RunStatus.failed.rawValue == "failed")
        #expect(RunStatus.cancelled.rawValue == "cancelled")
        #expect(RunStatus.timeout.rawValue == "timeout")
        #expect(RunStatus.budgetExceeded.rawValue == "budget_exceeded")
    }

    @Test("Plan execution failure is a lifecycle event")
    func planExecutionFailureEventCategory() {
        #expect(TaskEvent.categoryFor(type: "plan.execution.failed") == "lifecycle")
    }
}
