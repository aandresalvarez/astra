import Foundation
import SwiftData
import Testing
import ASTRACore
import ASTRAModels
import ASTRAPersistence
@testable import ASTRA

@Suite("One task with every answer of a routine")
@MainActor
struct RoutineThreadTests {
    private let start = Date().addingTimeInterval(-86_400)

    private func hour(_ number: Int) -> Date { start.addingTimeInterval(TimeInterval(number * 3_600)) }

    // MARK: - The first run

    @Test("The first run becomes the task that grows, with the plain name of the routine")
    func firstRun() async throws {
        let fixture = try RoutineFixture()
        let routine = fixture.routine()
        let first = fixture.run(of: routine, answer: "One", at: hour(1))
        #expect(first.title == "Daily report")
        fixture.deliver(first, of: routine)

        #expect(routine.sourceTaskID == first.id)
        #expect(!first.isDone)
        #expect(first.runs.count == 1)
        #expect(routine.runResults.map(\.taskID) == [first.id.uuidString])
        await fixture.finish()
    }

    @Test("A failed first run can grow, and one without a run or that was stopped can not", arguments: [
        (TaskStatus.completed, true), (.failed, true), (.budgetExceeded, true),
        (.cancelled, false), (.pendingUser, false), (.queued, false)
    ])
    func whoCanGrow(status: TaskStatus, canGrow: Bool) throws {
        let fixture = try RoutineFixture()
        let routine = fixture.routine()
        #expect(RoutineThread.canGrow(fixture.run(of: routine, status)) == canGrow)
        #expect(!RoutineThread.canGrow(fixture.task("Never started", status)))
    }

    @Test("After a stopped run, the next one is the task that grows")
    func stoppedFirstRun() async throws {
        let fixture = try RoutineFixture()
        let routine = fixture.routine()
        let stopped = fixture.run(of: routine, .cancelled, .cancelled, at: hour(1))
        fixture.deliver(stopped, of: routine)
        #expect(routine.sourceTaskID == nil)
        let second = fixture.run(of: routine, answer: "Two", at: hour(2))
        fixture.deliver(second, of: routine)
        #expect(routine.sourceTaskID == second.id)
        #expect(!stopped.isDone && !second.isDone)
        await fixture.finish()
    }

    @Test("A run that becomes the task that grows loses the date in its title")
    func titleOfAdopted() throws {
        let fixture = try RoutineFixture()
        let routine = fixture.routine()
        let task = fixture.task("Daily report — Jan 4, 8:00 AM")
        RoutineThread.adopt(task, for: routine)
        #expect(task.title == "Daily report")
        // A person gave it a name.
        let named = fixture.task("My report")
        RoutineThread.adopt(named, for: routine)
        #expect(named.title == "My report")
    }

    @Test("A run with a task of its own says when it ran")
    func titleWithDate() throws {
        let fixture = try RoutineFixture()
        let separate = fixture.routine(answers: .newTask)
        #expect(RoutineThread.title(for: separate, at: start, in: fixture.context).hasPrefix("Daily report — "))
        let growing = fixture.routine("Grows")
        growing.sourceTaskID = fixture.task("Grows").id
        #expect(RoutineThread.title(for: growing, at: start, in: fixture.context).hasPrefix("Grows — "))
    }

    // MARK: - Later runs

    @Test("A later run is added to the task that grows, and its own task closes")
    func laterRun() async throws {
        let fixture = try RoutineFixture()
        let routine = fixture.routine()
        let first = fixture.run(of: routine, answer: "One", at: hour(1))
        fixture.deliver(first, of: routine)
        first.isDone = true
        let second = fixture.run(of: routine, .failed, .failed, answer: "Two", at: hour(2))
        fixture.deliver(second, of: routine)

        #expect(routine.sourceTaskID == first.id)
        #expect(second.isDone)
        #expect(second.chainedFromID == first.id)
        #expect(first.runs.sorted { $0.startedAt < $1.startedAt }.map(\.output) == ["One", "Two"])
        // The person sees it again, with the state of the last answer.
        #expect(!first.isDone)
        #expect(first.status == .failed)
        #expect(routine.runResults.map(\.taskID) == [first.id.uuidString, second.id.uuidString])
        await fixture.finish()
    }

    @Test("What a person does in the task that grows is not a run", arguments: [TaskStatus.running, .pendingUser])
    func replies(status: TaskStatus) async throws {
        let fixture = try RoutineFixture()
        let routine = fixture.routine()
        let first = fixture.run(of: routine, answer: "One", at: hour(1))
        fixture.deliver(first, of: routine)
        fixture.add("A reply", to: first, at: hour(2))
        // The app saves a run before its agent starts, so no answer comes
        // while one is not saved.
        try fixture.context.save()
        fixture.deliver(first, of: routine)
        #expect(routine.runResults.count == 1)
        #expect(!first.isDone)

        // An answer that comes meanwhile does not end what goes on there.
        first.status = status
        try fixture.context.save()
        let second = fixture.run(of: routine, answer: "Two", at: hour(3))
        fixture.deliver(second, of: routine)
        #expect(first.status == status)
        #expect(first.runs.sorted { $0.startedAt < $1.startedAt }.map(\.output) == ["One", "A reply", "Two"])
        let id = first.id
        let stored = try ModelContext(fixture.container).fetch(FetchDescriptor<TaskRun>(sortBy: [SortDescriptor(\.startedAt)]))
        #expect(stored.filter { $0.task?.id == id }.map(\.output) == ["One", "A reply", "Two"])
        await fixture.finish()
    }

    @Test("When the task that grew is deleted, the next run is the new one")
    func deletedSource() async throws {
        let fixture = try RoutineFixture()
        let routine = fixture.routine()
        let first = fixture.run(of: routine, answer: "One", at: hour(1))
        fixture.deliver(first, of: routine)
        let second = fixture.run(of: routine, answer: "Two", at: hour(2))
        fixture.deliver(second, of: routine)
        await fixture.finish()
        #expect(TaskEventOwnership.delete(first, in: fixture.context))
        try fixture.context.save()

        let third = fixture.run(of: routine, answer: "Three", at: hour(3))
        #expect(third.title == "Daily report")
        fixture.deliver(third, of: routine)
        #expect(routine.sourceTaskID == third.id)
        #expect(!third.isDone)
        // Its answer is nowhere else now, so it is in the lists again.
        #expect(!RoutineMergedRuns(in: try fixture.tasks()).contains(second))
        await fixture.finish()
    }

    @Test("The agent can read the answer of an added run")
    func turnFile() async throws {
        let fixture = try RoutineFixture(hasFolder: true)
        let routine = fixture.routine()
        let first = fixture.run(of: routine, answer: "One", at: hour(1))
        fixture.deliver(first, of: routine)
        fixture.deliver(fixture.run(of: routine, answer: "The second answer", at: hour(2)), of: routine)

        let folder = try TaskWorkspaceAccess(task: first).ensureTaskFolder()
        let files = FileManager.default.enumerator(at: URL(fileURLWithPath: folder), includingPropertiesForKeys: nil)?
            .compactMap { $0 as? URL } ?? []
        let turns = files.filter { $0.lastPathComponent.hasPrefix("turn_") }
        #expect(turns.count == 1)
        let turn = try String(contentsOf: try #require(turns.first), encoding: .utf8)
        #expect(turn.contains("The second answer"))
        await fixture.finish()
    }

    // MARK: - The lists

    private struct Lists {
        let growing: AgentTask, merged: AgentTask, separate: AgentTask, own: AgentTask
    }

    /// A routine that first made a new task each time, and then one that grows.
    private func lists(_ fixture: RoutineFixture) async throws -> Lists {
        let routine = fixture.routine(answers: .newTask)
        let separate = fixture.run(of: routine, answer: "Zero", at: hour(1))
        separate.title = "Separate run"
        fixture.deliver(separate, of: routine)
        separate.isDone = true
        routine.resultMode = .sameThread
        let growing = fixture.run(of: routine, answer: "One", at: hour(2))
        fixture.deliver(growing, of: routine)
        let merged = fixture.run(of: routine, answer: "Two", at: hour(3))
        merged.title = "Merged run"
        fixture.deliver(merged, of: routine)
        let own = fixture.task("Own task")
        own.isDone = true
        await fixture.finish()
        try fixture.context.save()
        return Lists(growing: growing, merged: merged, separate: separate, own: own)
    }

    @Test("A run that was added elsewhere is in no list and no count")
    func hidden() async throws {
        let fixture = try RoutineFixture()
        let lists = try await lists(fixture)
        let tasks = try fixture.tasks()
        #expect(tasks.count == 4)
        let shown: Set<String> = [lists.growing.title, "Separate run", "Own task"]

        #expect(Set(WorkspaceTasksPageContent.boardTasks(tasks).map(\.title)) == shown)
        #expect(Set(WorkspaceTaskPickerEntry.entries(from: tasks).map(\.title)) == shown)
        let latest = WorkspaceOverviewLatestTasks(tasks: tasks)
        #expect(latest.total == 3)
        #expect(!latest.rows.contains { $0.id == lists.merged.id })
        let all = AllTasksContent(tasks: tasks, activities: [:])
        #expect(Set(all.sections.flatMap(\.rows).map(\.title)) == shown)
        #expect(WorkspaceBarActivityModel.taskCounts(of: tasks) == [fixture.workspace.id: 3])
        #expect(WorkspaceArchiveContents(of: fixture.workspace, in: fixture.context).tasks == 3)
        for text in ["", "run", "task"] {
            let found = SearchPanelOverlayResults.navigationList(searchText: text, tasks: tasks, workspaces: [fixture.workspace])
            #expect(!found.rows.contains { $0.title == "Merged run" }, "\(text)")
        }
        let found = SearchPanelOverlayResults.navigationList(searchText: "Separate", tasks: tasks, workspaces: [])
        #expect(found.rows.map(\.title) == ["Separate run"])
    }

    @Test("Another place for the answers does not change what the lists show")
    func otherAnswers() async throws {
        let fixture = try RoutineFixture()
        _ = try await lists(fixture)
        let routine = try #require(fixture.workspace.schedules.first)
        let before = Set(WorkspaceTasksPageContent.boardTasks(try fixture.tasks()).map(\.id))
        let source = routine.sourceTaskID
        let editor = RoutineEditor(modelContext: fixture.context, persist: { _, _, _ in }, defaults: fixture.defaults)
        for answers in [RoutineAnswers.newTaskEachTime, .sameTask] {
            try editor.setAnswers(answers, of: routine)
            #expect(Set(WorkspaceTasksPageContent.boardTasks(try fixture.tasks()).map(\.id)) == before)
            #expect(routine.sourceTaskID == source)
        }
    }

    @Test("A task of a template chain is not a run that was added")
    func chains() throws {
        let fixture = try RoutineFixture()
        let first = fixture.task("Before")
        let second = fixture.task("Main")
        second.chainedFromID = first.id
        second.isDone = true
        let merged = RoutineMergedRuns(in: [first, second])
        #expect(merged.isEmpty)
        #expect(!merged.contains(second))
        #expect(RoutineMergedRuns.leftOut(of: [first, second]).count == 2)
    }

    @Test("A run is seen again in its own workspace when a copy of the workspace still has the task that grows")
    func copies() throws {
        let fixture = try RoutineFixture()
        let copy = Workspace(name: "Study (copy)", primaryPath: "/tmp/astra-routines-copy")
        fixture.context.insert(copy)
        let growing = fixture.task("Report"), run = fixture.task("Report, later"), growingCopy = fixture.task("Report"), runCopy = fixture.task("Report, later")
        (growingCopy.id, runCopy.id) = (growing.id, run.id)
        for task in [growingCopy, runCopy] { task.workspace = copy }
        for task in [run, runCopy] { (task.chainedFromID, task.originScheduleID, task.isDone) = (growing.id, UUID(), true) }
        try fixture.context.save()

        let all = RoutineMergedRuns(in: [growing, run, growingCopy, runCopy])
        #expect(all.contains(run) && all.contains(runCopy))
        // The person deleted the task that grew in one of the two.
        let left = RoutineMergedRuns(in: [run, growingCopy, runCopy])
        #expect(!left.contains(run) && left.contains(runCopy))
        #expect(RoutineMergedRuns.leftOut(of: [run, growingCopy, runCopy]).map(\.persistentModelID) == [run, growingCopy].map(\.persistentModelID))
    }

    @Test("The task of a run stays in the lists when the task that grows has only a part of it", arguments: [
        "two turns", "a message", "a planning message"
    ])
    func onlyAPart(what: String) async throws {
        let fixture = try RoutineFixture()
        let routine = fixture.routine()
        fixture.deliver(fixture.run(of: routine, answer: "One", at: hour(1)), of: routine)
        let second = fixture.run(of: routine, answer: "A question", at: hour(2))
        switch what {
        case "two turns": fixture.add("Two", to: second, at: hour(3))
        case "a message":
            fixture.context.insert(TaskEvent(task: second, eventType: TaskEventTypes.Conversation.userMessage, payload: "Yes"))
        default:
            fixture.context.insert(TaskEvent(task: second, type: TaskPlanConversationEventTypes.userMessage, payload: "Yes"))
        }
        fixture.deliver(second, of: routine)

        let growing = try #require(try fixture.tasks().first { $0.id == routine.sourceTaskID })
        #expect(growing.runs.count == 2)
        #expect(second.isDone)
        #expect(second.chainedFromID == nil)
        let tasks = try fixture.tasks()
        #expect(!RoutineMergedRuns(in: tasks).contains(second))
        #expect(WorkspaceTasksPageContent.boardTasks(tasks).contains { $0.id == second.id })
        // The next start of the app does not hide it either.
        #expect(RoutineThread.markRunsMergedBefore(in: fixture.context, defaults: fixture.defaults) == 0)
        #expect(second.chainedFromID == nil)
        await fixture.finish()
    }

    @Test("A task of an added run where a person writes stays in the lists when it closes again")
    func replyInAnAddedRun() async throws {
        let fixture = try RoutineFixture()
        let routine = fixture.routine()
        fixture.deliver(fixture.run(of: routine, answer: "One", at: hour(1)), of: routine)
        let second = fixture.run(of: routine, answer: "Two", at: hour(2))
        fixture.deliver(second, of: routine)
        #expect(RoutineMergedRuns(in: try fixture.tasks()).contains(second))

        guard case .success = TaskConversationContinuationService.continueConversation(
            message: "Why is it lower?", attachmentPaths: [], task: second, policyLevel: .review,
            source: "test", traceID: "test", taskQueue: fixture.queue, modelContext: fixture.context
        ) else { Issue.record("The message was not saved"); return }
        #expect(!second.isDone)
        await fixture.finish()
        second.isDone = true
        #expect(!RoutineMergedRuns(in: try fixture.tasks()).contains(second))
    }

    @Test("Runs that an earlier version added are found by their copy, once")
    func addedBefore() async throws {
        let fixture = try RoutineFixture()
        let routine = fixture.routine()
        let source = fixture.task("Source")
        routine.sourceTaskID = source.id
        let added = fixture.run(of: routine, answer: "Two", at: hour(2))
        fixture.add("Two", to: source, at: hour(2))
        // The routine made a new task each time then, and a person closed it.
        let closed = fixture.run(of: routine, answer: "One", at: hour(1))
        for task in [added, closed] { task.isDone = true }
        try fixture.context.save()

        #expect(RoutineThread.markRunsMergedBefore(in: fixture.context, defaults: fixture.defaults) == 1)
        #expect(added.chainedFromID == source.id)
        #expect(closed.chainedFromID == nil)
        #expect(RoutineThread.markRunsMergedBefore(in: fixture.context, defaults: fixture.defaults) == 0)
        await fixture.finish()
    }

    @Test("A later start reads the closed tasks again only when there are more or fewer")
    func readsThemOnce() async throws {
        let fixture = try RoutineFixture()
        let routine = fixture.routine()
        let source = fixture.task("Source")
        routine.sourceTaskID = source.id
        let closed = fixture.run(of: routine, answer: "One", at: hour(1))
        closed.isDone = true
        #expect(RoutineThread.markRunsMergedBefore(in: fixture.context, defaults: fixture.defaults) == 0)

        // A copy never comes later than this. It shows whether the task was read.
        fixture.add("One", to: source, at: hour(1))
        #expect(RoutineThread.markRunsMergedBefore(in: fixture.context, defaults: fixture.defaults) == 0)
        #expect(closed.chainedFromID == nil)

        // As an import of an older workspace does.
        let imported = fixture.run(of: routine, answer: "Two", at: hour(2))
        imported.isDone = true
        fixture.add("Two", to: source, at: hour(2))
        #expect(RoutineThread.markRunsMergedBefore(in: fixture.context, defaults: fixture.defaults) == 2)
        #expect(imported.chainedFromID == source.id)
        await fixture.finish()
    }

    @Test("A scheduler marks them when it starts, and reads nothing when it is stopped at once")
    func markedAtTheStart() async throws {
        let fixture = try RoutineFixture()
        let routine = fixture.routine()
        let source = fixture.task("Source")
        routine.sourceTaskID = source.id
        let added = fixture.run(of: routine, answer: "Two", at: hour(2))
        added.isDone = true
        fixture.add("Two", to: source, at: hour(2))
        try fixture.context.save()

        let scheduler = TaskScheduler(defaults: fixture.defaults)
        scheduler.start(modelContext: fixture.context, taskQueue: fixture.queue)
        scheduler.stop()
        try await Task.sleep(for: .milliseconds(50))
        #expect(added.chainedFromID == nil)

        scheduler.start(modelContext: fixture.context, taskQueue: fixture.queue)
        for _ in 0..<500 where added.chainedFromID == nil { try await Task.sleep(for: .milliseconds(10)) }
        scheduler.stop()
        #expect(added.chainedFromID == source.id)
        await fixture.finish()
    }
}
