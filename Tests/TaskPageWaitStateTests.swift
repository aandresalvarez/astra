import Foundation
import SwiftData
import Testing
import ASTRAModels
import ASTRAPersistence
@testable import ASTRA

/// A task that waits for the person at its page needs them, in every list.
@Suite("Page wait in the lists")
@MainActor
struct TaskPageWaitStateTests {
    private let container: ModelContainer
    private let workspace = Workspace(name: "Example reports", primaryPath: "")
    private var context: ModelContext { container.mainContext }

    init() throws {
        container = try ModelContainer(
            for: ASTRASchema.current, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        container.mainContext.insert(workspace)
    }

    private func task(
        _ status: TaskStatus = .completed, title: String = "Example task", done: Bool = false, unread: Bool = false
    ) -> AgentTask {
        let task = AgentTask(title: title, goal: "example", workspace: workspace)
        context.insert(task)
        task.status = status
        task.isDone = done
        task.unreadAt = unread ? Date() : nil
        return task
    }

    private func waits(_ wait: TaskPageWait, _ tasks: AgentTask...) -> TaskPageWaits {
        TaskPageWaits(byTask: Dictionary(uniqueKeysWithValues: tasks.map { ($0.persistentModelID, wait) }))
    }

    private func running(_ task: AgentTask) -> [PersistentIdentifier: TaskActivityPresentation] {
        [task.persistentModelID: TaskActivityPresentation(taskID: task.id, kind: .running, request: nil)]
    }

    // MARK: The rule

    @Test("A sign-in counts whatever the run does", arguments: [
        TaskStatus.running, .queued, .pendingUser, .completed, .failed, .cancelled, .budgetExceeded
    ])
    func signIn(status: TaskStatus) {
        let task = task(status)
        #expect(waits(.signIn, task).wait(of: task, activity: running(task)[task.persistentModelID]) == .signIn)
    }

    @Test("A page that the person kept counts until a message starts the task again")
    func control() {
        for status in [TaskStatus.pendingUser, .completed, .failed, .cancelled, .budgetExceeded] {
            let task = task(status)
            #expect(waits(.control, task).wait(of: task) == .control)
            for kind in [TaskActivityPresentation.Kind.running, .waitingForWorker, .waitingForResource, .starting] {
                let activity = TaskActivityPresentation(taskID: task.id, kind: kind, request: nil)
                #expect(waits(.control, task).wait(of: task, activity: activity) == nil)
            }
        }
        for status in [TaskStatus.running, .queued] {
            let task = task(status)
            #expect(waits(.control, task).wait(of: task) == nil)
        }
    }

    @Test("A closed task, a draft and a task of an archived workspace ask for nothing")
    func quiet() {
        let closed = task(done: true)
        let draft = task(.draft)
        let open = task()
        let other = task()
        let all = waits(.signIn, closed, draft, open)
        #expect(all.wait(of: closed) == nil)
        #expect(all.wait(of: draft) == nil)
        #expect(all.wait(of: other) == nil)
        #expect(all.tasks(among: [closed, draft, open, other], activities: [:]) == [open.persistentModelID])

        workspace.archivedAt = Date()
        #expect(all.wait(of: open) == nil)
        #expect(all.tasks(among: [closed, draft, open, other], activities: [:]).isEmpty)
    }

    // MARK: The lists

    @Test("The bar counts it once, as something to do and not as a run or a new result")
    func bar() {
        let signIn = task(.running, unread: true)
        let kept = task(unread: true)
        let finished = task(unread: true)
        let waits = TaskPageWaits(byTask: [signIn.persistentModelID: .signIn, kept.persistentModelID: .control])
        let counts = WorkspaceBarActivity.counts(
            tasks: [signIn, kept, finished], activities: running(signIn), waits: waits)
        #expect(counts.byWorkspace[workspace.id] == WorkspaceBarActivity(needsYou: 2, unread: 1))
        #expect(counts.total == WorkspaceBarActivity(needsYou: 2, unread: 1))
        // It has nothing else to say, so only the wait brings it in.
        #expect(WorkspaceBarActivity.counts(tasks: [task()], activities: [:]).total.isEmpty)
        let quiet = task()
        #expect(WorkspaceBarActivity.counts(tasks: [quiet], activities: [:], waits: self.waits(.control, quiet)).total
            == WorkspaceBarActivity(needsYou: 1))
    }

    @Test("A closed task is not counted")
    func closedInTheBar() {
        let closed = task(done: true)
        let counts = WorkspaceBarActivity.counts(
            tasks: [closed], activities: [:], waits: waits(.signIn, closed))
        #expect(counts.total.isEmpty)
        #expect(counts.byWorkspace.isEmpty)
    }

    @Test("All tasks shows it with the ones that need the person, and says why")
    func allTasks() throws {
        let signIn = task(.running, title: "Sign in")
        let kept = task(title: "Kept")
        let finished = task(title: "Finished")
        let waits = TaskPageWaits(byTask: [signIn.persistentModelID: .signIn, kept.persistentModelID: .control])
        let content = AllTasksContent(
            tasks: [signIn, kept, finished], activities: running(signIn), waits: waits)
        let rows = try #require(content.sections.first { $0.group == .needsYou }).rows
        #expect(Set(rows.map(\.title)) == ["Sign in", "Kept"])
        #expect(rows.first { $0.title == "Sign in" }?.decision == "The page needs you to sign in.")
        #expect(rows.first { $0.title == "Kept" }?.decision == "The task waits until you give the page back.")
        #expect(rows.allSatisfy { $0.liveState?.title == "Needs input" && $0.stop == nil })
        #expect(!content.sections.contains { $0.group == .running })
    }

    @Test("A streamed answer does not change the page while the task waits")
    func streaming() {
        let signIn = task(.running)
        // The start of a minute, so that a second later is the same minute.
        signIn.updatedAt = Date(timeIntervalSinceReferenceDate: 6_000)
        func content() -> AllTasksContent {
            AllTasksContent(tasks: [signIn], activities: running(signIn), waits: waits(.signIn, signIn))
        }
        let before = content()
        signIn.updatedAt = signIn.updatedAt.addingTimeInterval(1)
        #expect(content() == before)
    }

    @Test("The page comes before the repair of a capability")
    func beforeACapability() throws {
        let failed = task(.failed)
        let stop = CapabilityStopFixture.signIn(at: Date(), workspace: workspace.id)
        let content = AllTasksContent(
            tasks: [failed], activities: [:], stops: [failed.persistentModelID: stop], waits: waits(.signIn, failed))
        let row = try #require(content.sections.first?.rows.first)
        #expect(row.group == .needsYou)
        #expect(row.decision == "The page needs you to sign in.")
        #expect(row.stop == nil)
        #expect(WorkspaceHeaderTaskState.resolve(
            status: .failed, isDone: false, stop: stop, wait: .signIn).title == "Needs input")
    }

    @Test("The header says that it needs input, and why")
    func header() {
        let task = task(.running)
        let activity = running(task)[task.persistentModelID]
        let shown = WorkspaceHeaderTask(task: task, activity: activity, wait: .signIn)
        #expect(shown.state.title == "Needs input")
        #expect(shown.state.detail == "The page needs you to sign in.")
        #expect(shown.state.needsPerson)
        #expect(!shown.canClose)
        #expect(WorkspaceHeaderTask(task: task, activity: activity).state.title == "Running")
        #expect(WorkspaceHeaderTaskState.waiting(.control).detail == "The task waits until you give the page back.")
        // The same words and the same mark as a question of the task.
        let question = WorkspaceHeaderTaskState.resolve(status: .pendingUser, isDone: false)
        #expect(shown.state.title == question.title)
        #expect(shown.state.symbolName == question.symbolName)
        #expect(shown.state.color == question.color)
    }

    @Test("The task list puts it under Needs input, in order of the last activity")
    func picker() {
        let signIn = task(.running, title: "Sign in")
        let kept = task(title: "Kept", unread: true)
        let question = task(.pendingUser, title: "Question")
        let other = task(.running, title: "Other")
        for (minute, task) in [signIn, kept, question].enumerated() {
            task.updatedAt = Date(timeIntervalSince1970: TimeInterval(minute * 60))
        }
        let waits = TaskPageWaits(byTask: [signIn.persistentModelID: .signIn, kept.persistentModelID: .control])
        let entries = WorkspaceTaskPickerEntry.entries(
            from: [signIn, kept, question, other], activities: running(signIn), waits: waits)
        #expect(entries.filter { $0.group == .needsInput }.map(\.title) == ["Question", "Kept", "Sign in"])
        #expect(entries.filter { $0.group == .running }.map(\.title) == ["Other"])
        #expect(entries.allSatisfy { !$0.hasNewResult })
        #expect(entries.first { $0.title == "Kept" }?.state.detail == "The task waits until you give the page back.")
    }

    @Test("The Overview shows it first, whatever happened last")
    func overview() throws {
        let kept = task(unread: true)
        kept.updatedAt = Date(timeIntervalSinceNow: -30 * 86_400)
        let finished = task()
        let latest = WorkspaceOverviewLatestTasks(tasks: [finished, kept], waits: waits(.control, kept))
        let first = try #require(latest.rows.first)
        #expect(first.id == kept.id)
        #expect(first.state.title == "Needs input")
        #expect(!first.isUnread)
        #expect(WorkspaceOverviewLatestTasks(tasks: [finished, kept]).rows.first?.id == finished.id)
    }

    @Test("The board has it at the top of Review, also while its run is on")
    func board() {
        let signIn = task(.running)
        signIn.createdAt = Date(timeIntervalSinceNow: -31 * 86_400)
        signIn.updatedAt = Date(timeIntervalSinceNow: -30 * 86_400)
        let result = task(unread: true)
        let atPage: Set = [signIn.persistentModelID]
        let content = KanbanPageContent(
            tasks: [result, signIn], context: .init(asking: atPage, atPage: atPage))
        #expect(content.lanes.map(\.category) == [.review, .done])
        #expect(content[.review].tasks.map(\.id) == [signIn.id, result.id])
        #expect(content[.review].older.isEmpty)
        #expect(KanbanPageContent(tasks: [result, signIn])[.running].tasks.map(\.id) == [signIn.id])

        let line = KanbanPageCardLine(
            task: signIn, category: .review, activity: running(signIn)[signIn.persistentModelID], wait: .signIn)
        #expect(line.state?.title == "Needs input")
    }

    @Test("A card moves when the wait starts and when it ends")
    func boardFollows() {
        let task = task(.running)
        let cache = KanbanPageContentCache()
        let now = Date()
        func lane(_ atPage: Set<PersistentIdentifier>) -> KanbanCategory? {
            cache.content(for: [task], context: .init(now: now, asking: atPage, atPage: atPage))
                .lanes.first { !$0.tasks.isEmpty }?.category
        }
        #expect(lane([]) == .running)
        #expect(lane([task.persistentModelID]) == .review)
        #expect(lane([]) == .running)
    }

    // MARK: The model of the bar

    @Test("A refresh shows who waits now, in the counts, on the page and in the list")
    func model() async throws {
        let task = task()
        try context.save()

        final class Source { var waits = TaskPageWaits() }
        let source = Source()
        let model = WorkspaceBarActivityModel(waits: { source.waits })
        model.taskStore.loadIfNeeded(context: context)
        for _ in 0..<2_000 where model.taskStore.tasks.isEmpty { try await Task.sleep(for: .milliseconds(2)) }
        model.refresh(requests: [])
        model.showAllTasks()
        #expect(model.total.isEmpty)

        source.waits = waits(.signIn, task)
        model.refresh(requests: [])
        #expect(model.byWorkspace[workspace.id] == WorkspaceBarActivity(needsYou: 1))
        #expect(model.allTasks?.needsYouTaskIDs == [task.persistentModelID])
        #expect(model.pickerEntries(in: workspace, requests: []).map(\.group) == [.needsInput])

        task.isDone = true
        model.refresh(requests: [])
        #expect(model.total.isEmpty)
        #expect(model.pickerEntries(in: workspace, requests: []).map(\.group) == [.closed])
    }
}
