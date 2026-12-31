import Foundation
import SwiftData
import Testing
import ASTRAModels
import ASTRAPersistence
@testable import ASTRA

@Suite("Workspace bar activity")
@MainActor
struct WorkspaceBarActivityTests {
    private func container() throws -> ModelContainer {
        try ModelContainer(
            for: ASTRASchema.current,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
    }

    @discardableResult
    private func task(
        _ status: TaskStatus,
        in workspace: Workspace?,
        done: Bool = false,
        unread: Bool = false,
        context: ModelContext
    ) -> AgentTask {
        let task = AgentTask(title: "Example task", goal: "example")
        context.insert(task)
        task.workspace = workspace
        task.status = status
        task.isDone = done
        task.unreadAt = unread ? Date() : nil
        return task
    }

    private func request(
        for task: AgentTask,
        _ state: TaskTurnRequestState,
        blocker: String? = nil,
        context: ModelContext
    ) -> TaskTurnRequest {
        let request = TaskTurnRequest(task: task, messageEventID: UUID(), sequence: 1, state: state)
        request.blockerSummary = blocker
        context.insert(request)
        return request
    }

    private func counts(_ context: ModelContext, requests: [TaskTurnRequest] = []) throws -> [UUID: WorkspaceBarActivity] {
        let tasks = try context.fetch(FetchDescriptor<AgentTask>())
        return WorkspaceBarActivity.counts(
            tasks: tasks,
            activities: TaskActivityPresentation.resolveByOwner(tasks: tasks, requests: requests)
        ).byWorkspace
    }

    @Test("Counts belong to the workspace of each task, and a quiet workspace has none")
    func countsPerWorkspace() throws {
        let container = try container()
        let context = container.mainContext
        let reports = Workspace(name: "Example reports", primaryPath: "")
        let site = Workspace(name: "Example site", primaryPath: "")
        let quiet = Workspace(name: "Example archive", primaryPath: "")
        for workspace in [reports, site, quiet] { context.insert(workspace) }
        task(.pendingUser, in: reports, context: context)
        task(.pendingUser, in: reports, context: context)
        task(.running, in: reports, context: context)
        task(.completed, in: site, unread: true, context: context)
        task(.failed, in: site, unread: true, context: context)
        task(.completed, in: quiet, context: context)
        task(.draft, in: quiet, context: context)
        task(.running, in: nil, context: context)

        let counts = try counts(context)
        #expect(counts == [
            reports.id: WorkspaceBarActivity(needsYou: 2, live: SidebarWorkspaceActivityCounts(running: 1)),
            site.id: WorkspaceBarActivity(unread: 2)
        ])
    }

    @Test("A closed task asks for nothing")
    func closedTasksAreQuiet() throws {
        let container = try container()
        let context = container.mainContext
        let workspace = Workspace(name: "Example reports", primaryPath: "")
        context.insert(workspace)
        task(.pendingUser, in: workspace, done: true, unread: true, context: context)
        task(.completed, in: workspace, done: true, unread: true, context: context)
        task(.running, in: workspace, done: true, context: context)
        #expect(try counts(context).isEmpty)
    }

    @Test("An archived workspace asks for nothing, and is not in the total")
    func archivedWorkspaceIsQuiet() throws {
        let container = try container()
        let context = container.mainContext
        let reports = Workspace(name: "Example reports", primaryPath: "")
        let old = Workspace(name: "Old site", primaryPath: "")
        for workspace in [reports, old] { context.insert(workspace) }
        task(.pendingUser, in: reports, context: context)
        task(.pendingUser, in: old, context: context)
        task(.failed, in: old, unread: true, context: context)
        old.archivedAt = Date()
        let tasks = try context.fetch(FetchDescriptor<AgentTask>())
        func counted() -> (byWorkspace: [UUID: WorkspaceBarActivity], total: WorkspaceBarActivity) {
            let counts = WorkspaceBarActivity.counts(
                tasks: tasks, activities: TaskActivityPresentation.resolveByOwner(tasks: tasks, requests: []))
            return (counts.byWorkspace, counts.total)
        }
        #expect(counted().byWorkspace == [reports.id: WorkspaceBarActivity(needsYou: 1)])
        #expect(counted().total == WorkspaceBarActivity(needsYou: 1))
        old.archivedAt = nil
        #expect(counted().total == WorkspaceBarActivity(needsYou: 2, unread: 1))
    }

    @Test("A question that is also unread is one thing to do, not two")
    func questionIsNotAlsoUnread() throws {
        let container = try container()
        let context = container.mainContext
        let workspace = Workspace(name: "Example reports", primaryPath: "")
        context.insert(workspace)
        task(.pendingUser, in: workspace, unread: true, context: context)
        #expect(try counts(context)[workspace.id] == WorkspaceBarActivity(needsYou: 1))
    }

    @Test("An answered question counts as the work it started")
    func answeredQuestionRuns() throws {
        let container = try container()
        let context = container.mainContext
        let workspace = Workspace(name: "Example reports", primaryPath: "")
        context.insert(workspace)
        let answered = task(.pendingUser, in: workspace, context: context)
        let running = request(for: answered, .running, context: context)
        // A question in the middle of the run: nothing moves until the answer.
        #expect(try counts(context, requests: [running])[workspace.id] == WorkspaceBarActivity(needsYou: 1))
        answered.status = .running
        #expect(try counts(context, requests: [running])[workspace.id]
            == WorkspaceBarActivity(live: SidebarWorkspaceActivityCounts(running: 1)))
        answered.status = .pendingUser
        running.state = .waitingForWorker
        #expect(try counts(context, requests: [running])[workspace.id]
            == WorkspaceBarActivity(live: SidebarWorkspaceActivityCounts(waiting: 1)))
    }

    @Test("A message that waits for the person's decision needs them; one that waits for a task does not")
    func decisionNeedsYou() throws {
        let container = try container()
        let context = container.mainContext
        let workspace = Workspace(name: "Example reports", primaryPath: "")
        context.insert(workspace)
        let held = task(.completed, in: workspace, context: context)
        let waiting = request(
            for: held, .waitingForResource,
            blocker: RuntimeWorkspaceReviewWording.decisionPrefix + "2 earlier runs still hold this workspace.",
            context: context
        )
        #expect(try counts(context, requests: [waiting])[workspace.id] == WorkspaceBarActivity(needsYou: 1))
        waiting.blockerSummary = "Waiting for “Example export” to finish."
        #expect(try counts(context, requests: [waiting])[workspace.id]
            == WorkspaceBarActivity(live: SidebarWorkspaceActivityCounts(waiting: 1)))
    }

    @Test("Running, waiting and unread agree with the sidebar the bar replaces")
    func agreesWithSidebarIndex() throws {
        let container = try container()
        let context = container.mainContext
        let workspace = Workspace(name: "Example reports", primaryPath: "")
        context.insert(workspace)
        var requests: [TaskTurnRequest] = []
        // The sidebar says nothing about a task that is queued without a
        // message. The board shows it, so the bar counts it.
        for status in TaskStatus.allCases where status != .queued {
            for isDone in [false, true] {
                task(status, in: workspace, done: isDone, context: context)
                task(status, in: workspace, done: isDone, unread: status != .pendingUser, context: context)
                for state in [TaskTurnRequestState.running, .admitted, .waitingForWorker, .waitingForResource] {
                    let owner = task(status, in: workspace, done: isDone, context: context)
                    requests.append(request(for: owner, state, context: context))
                }
            }
        }
        let tasks = try context.fetch(FetchDescriptor<AgentTask>())
        let index = SidebarTaskIndex(
            tasks: tasks, searchText: "",
            ownerActivities: TaskActivityPresentation.resolveByOwner(tasks: tasks, requests: requests))
        let own = try #require(try counts(context, requests: requests)[workspace.id])
        // One difference: the sidebar counts a run that stands still at a
        // question as running, and the bar says that the task needs the person.
        let runs = Set(requests.filter { $0.state == .running }.map(\.taskID))
        let asking = tasks.filter { $0.status == .pendingUser && !$0.isDone && runs.contains($0.id) }
        #expect(asking.count == 1)
        #expect(own.live.running + asking.count == index.runningTaskCount(in: workspace))
        #expect(own.live.waiting == index.waitingTaskCount(in: workspace))
        #expect(own.unread == index.unreadTasks.count)
        #expect(own.unread > 0 && own.live.running > 0 && own.live.waiting > 0)
    }

    @Test("A task that the person put back in the queue waits, unless it is closed")
    func queuedByHand() throws {
        let container = try container()
        let context = container.mainContext
        let workspace = Workspace(name: "Example reports", primaryPath: "")
        context.insert(workspace)
        task(.queued, in: workspace, context: context)
        task(.queued, in: workspace, done: true, context: context)
        let own = try #require(try counts(context)[workspace.id])
        #expect(own == WorkspaceBarActivity(live: SidebarWorkspaceActivityCounts(running: 0, waiting: 1)))
    }

    @Test("Counts read as words, one or many")
    func words() {
        #expect(WorkspaceBarActivity().summary == "")
        #expect(WorkspaceBarActivity(
            needsYou: 1, live: SidebarWorkspaceActivityCounts(running: 1, waiting: 1), unread: 1
        ).summary == "1 task needs you, 1 task running, 1 task waiting, 1 new result")
        #expect(WorkspaceBarActivity(
            needsYou: 2, live: SidebarWorkspaceActivityCounts(running: 3, waiting: 4), unread: 5
        ).summary == "2 tasks need you, 3 tasks running, 4 tasks waiting, 5 new results")
    }

    @Test("A tile shows only the most urgent thing")
    func tileMark() {
        var activity = WorkspaceBarActivity(
            needsYou: 1, live: SidebarWorkspaceActivityCounts(running: 1, waiting: 1), unread: 1)
        #expect(WorkspaceBarTileMark.Kind(activity) == .needsYou)
        activity.needsYou = 0
        #expect(WorkspaceBarTileMark.Kind(activity) == .running)
        activity.live.running = 0
        #expect(WorkspaceBarTileMark.Kind(activity) == .waiting)
        activity.live.waiting = 0
        #expect(WorkspaceBarTileMark.Kind(activity) == .unread)
        activity.unread = 0
        #expect(WorkspaceBarTileMark.Kind(activity) == nil)
    }

    @Test("The model follows a task that changes state, and a delayed refresh reads the latest requests")
    func modelFollowsTasks() async throws {
        let container = try container()
        let context = container.mainContext
        let workspace = Workspace(name: "Example reports", primaryPath: "")
        context.insert(workspace)
        let example = task(.completed, in: workspace, context: context)
        let live = request(for: example, .waitingForWorker, context: context)
        try context.save()

        let model = WorkspaceBarActivityModel()
        model.taskStore.loadIfNeeded(context: context)
        model.refresh(requests: [live])
        #expect(model.byWorkspace[workspace.id]?.live.waiting == 1)

        let before = model.version(requests: [live])
        live.state = .running
        #expect(model.version(requests: [live]) != before)

        // The first change schedules the refresh; the second one arrives while
        // it waits and must not be lost.
        model.scheduleRefresh(requests: [live])
        model.scheduleRefresh(requests: [])
        for _ in 0..<600 where !model.byWorkspace.isEmpty {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        #expect(model.byWorkspace.isEmpty)
    }

    // MARK: One model for the bar and the header

    private final class Counter: @unchecked Sendable {
        var value = 0
    }

    @Test("The number on Tasks follows the rule of the board, and is unknown until it is counted")
    func taskCounts() throws {
        let container = try container()
        let context = container.mainContext
        let reports = Workspace(name: "Example reports", primaryPath: "")
        let site = Workspace(name: "Example site", primaryPath: "")
        let empty = Workspace(name: "Example empty", primaryPath: "")
        for workspace in [reports, site, empty] { context.insert(workspace) }
        for status in TaskStatus.allCases { task(status, in: reports, context: context) }
        task(.completed, in: reports, done: true, context: context)
        task(.queued, in: site, context: context)
        task(.running, in: nil, context: context)
        try context.save()

        let model = WorkspaceBarActivityModel()
        #expect(model.taskCount(in: reports.id) == nil)
        model.taskStore.loadIfNeeded(context: context)
        model.refresh(requests: [])
        for workspace in [reports, site, empty] {
            let total = WorkspaceOverviewLatestTasks(tasks: workspace.tasks).total
            #expect(model.taskCount(in: workspace.id) == total)
        }
        #expect(model.taskCount(in: site.id) == 1)
    }

    @Test("A streamed answer moves the version and publishes nothing")
    func streamedAnswerPublishesNothing() async throws {
        let container = try container()
        let context = container.mainContext
        let workspace = Workspace(name: "Example reports", primaryPath: "")
        context.insert(workspace)
        let example = task(.running, in: workspace, context: context)
        try context.save()
        let model = WorkspaceBarActivityModel()
        model.taskStore.loadIfNeeded(context: context)
        model.refresh(requests: [])

        let published = Counter()
        func observe() {
            withObservationTracking {
                _ = model.byWorkspace
                _ = model.taskCount(in: workspace.id)
            } onChange: { published.value += 1 }
        }
        observe()
        let version = model.version(requests: [])
        example.updatedAt = Date().addingTimeInterval(60)
        for _ in 0..<600 where model.version(requests: []) == version {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        #expect(model.version(requests: []) != version)
        model.refresh(requests: [])
        #expect(published.value == 0)

        // The same path does publish what a person can see.
        example.status = .draft
        model.refresh(requests: [])
        #expect(published.value == 1)
        #expect(model.taskCount(in: workspace.id) == 0)
        #expect(model.byWorkspace.isEmpty)
    }

    @Test("The task list has the tasks of its workspace, and opens the one that was picked")
    func pickerEntries() throws {
        let container = try container()
        let context = container.mainContext
        let reports = Workspace(name: "Example reports", primaryPath: "")
        let site = Workspace(name: "Example site", primaryPath: "")
        context.insert(reports)
        context.insert(site)
        let waiting = task(.completed, in: reports, context: context)
        let closed = task(.completed, in: reports, done: true, context: context)
        task(.draft, in: reports, context: context)
        task(.queued, in: site, context: context)
        let live = request(for: waiting, .waitingForWorker, context: context)
        try context.save()

        let model = WorkspaceBarActivityModel()
        model.taskStore.loadIfNeeded(context: context)
        let entries = model.pickerEntries(in: reports, requests: [live])
        #expect(Set(entries.map(\.id)) == [waiting.persistentModelID, closed.persistentModelID])
        let activity = try #require(model.activity(of: waiting, requests: [live]))
        #expect(activity.isWaiting)
        #expect(entries.first { $0.id == waiting.persistentModelID }?.state
            == .resolve(status: .completed, isDone: false, activity: activity))
        #expect(model.task(closed.persistentModelID) === closed)
        #expect(model.activity(of: closed, requests: [live]) == nil)
    }

    @Test("A task that the store does not hold yet still says what it does")
    func activityOfANewTask() throws {
        let container = try container()
        let context = container.mainContext
        let model = WorkspaceBarActivityModel()
        model.taskStore.loadIfNeeded(context: context)
        let new = task(.completed, in: nil, context: context)
        let live = request(for: new, .waitingForWorker, context: context)
        #expect(model.taskStore.tasks.isEmpty)
        #expect(model.activity(of: new, requests: [live])?.isWaiting == true)
    }

    @Test("A stopped model forgets its tasks, and counts again when the bar is back")
    func stoppedModel() throws {
        let container = try container()
        let context = container.mainContext
        let workspace = Workspace(name: "Example reports", primaryPath: "")
        context.insert(workspace)
        task(.running, in: workspace, context: context)
        try context.save()
        let model = WorkspaceBarActivityModel()
        model.taskStore.loadIfNeeded(context: context)
        model.refresh(requests: [])
        weak let store = model.taskStore

        model.stop()
        #expect(store == nil)
        #expect(model.byWorkspace.isEmpty)
        #expect(model.taskCount(in: workspace.id) == nil)

        model.taskStore.loadIfNeeded(context: context)
        model.refresh(requests: [])
        #expect(model.byWorkspace[workspace.id]?.live.running == 1)
        #expect(model.taskCount(in: workspace.id) == 1)
    }
}
