import Foundation
import SwiftData
import ASTRAModels

/// What a workspace has going on, as its row in the bar shows it: tasks that
/// need the person, tasks that run or wait for their turn, and unread results.
struct WorkspaceBarActivity: Equatable, Sendable {
    var needsYou = 0
    var live = SidebarWorkspaceActivityCounts()
    var unread = 0

    var isEmpty: Bool { needsYou == 0 && live.isEmpty && unread == 0 }

    /// The counts in words, for tooltips and VoiceOver. The most urgent first.
    var phrases: [String] {
        var phrases: [String] = []
        if needsYou > 0 { phrases.append(needsYou == 1 ? "1 task needs you" : "\(needsYou) tasks need you") }
        if live.running > 0 { phrases.append(Self.tasks(live.running, "running")) }
        if live.waiting > 0 { phrases.append(Self.tasks(live.waiting, "waiting")) }
        if unread > 0 { phrases.append(unread == 1 ? "1 new result" : "\(unread) new results") }
        return phrases
    }

    var summary: String { phrases.joined(separator: ", ") }

    static func + (lhs: Self, rhs: Self) -> Self {
        Self(
            needsYou: lhs.needsYou + rhs.needsYou,
            live: SidebarWorkspaceActivityCounts(
                running: lhs.live.running + rhs.live.running,
                waiting: lhs.live.waiting + rhs.live.waiting
            ),
            unread: lhs.unread + rhs.unread
        )
    }

    private static func tasks(_ count: Int, _ state: String) -> String {
        "\(count) \(count == 1 ? "task" : "tasks") \(state)"
    }
}

/// What one task has going on. The counts of the bar and the groups of All
/// tasks both come from here, so they cannot disagree.
enum WorkspaceBarTaskState: Hashable, Sendable {
    case needsYou
    case running
    case waiting
    case newResult

    /// The first that applies, or nil for a quiet task.
    ///
    /// The states follow `SidebarTaskIndex`, but a task has only one: who sent
    /// a new message has seen the last result. A task needs the person when its
    /// status says so, or when its saved message waits for their decision. One
    /// that asked and is running again no longer asks.
    init?(task: AgentTask, activity: TaskActivityPresentation?) {
        if let activity, activity.isRunning {
            // A closed task counts only while a message sent to it runs.
            guard !task.isDone || activity.request != nil else { return nil }
            self = .running
        } else if let activity, activity.isWaiting {
            self = activity.waitsForDecision ? .needsYou : .waiting
        } else if task.status == .pendingUser, !task.isDone {
            self = .needsYou
        } else if task.status == .queued, !task.isDone {
            // The person put it back in the queue of the board. It has no
            // message that waits, and the board shows it as queued.
            self = .waiting
        } else if SidebarTaskIndex.isUnreadTask(task) {
            self = .newResult
        } else {
            return nil
        }
    }
}

extension WorkspaceBarActivity {
    struct Counts: Equatable {
        /// A workspace with nothing to say has no entry.
        var byWorkspace: [UUID: WorkspaceBarActivity] = [:]
        /// Of every task, also of one that belongs to no workspace.
        var total = WorkspaceBarActivity()
    }

    /// The counts in one pass over the tasks the bar already holds. Each task
    /// joins one of them.
    static func counts(
        tasks: [AgentTask],
        activities: [PersistentIdentifier: TaskActivityPresentation]
    ) -> Counts {
        var counts = Counts()
        for task in tasks {
            let activity = activities[task.persistentModelID]
            // Most tasks are quiet. Leave them before the relationship is read.
            let status = task.status
            guard activity != nil || status == .pendingUser || status == .queued || task.unreadAt != nil,
                  let state = WorkspaceBarTaskState(task: task, activity: activity) else { continue }
            counts.total.add(state)
            if let workspaceID = task.workspace?.id { counts.byWorkspace[workspaceID, default: Self()].add(state) }
        }
        return counts
    }

    private mutating func add(_ state: WorkspaceBarTaskState) {
        switch state {
        case .needsYou: needsYou += 1
        case .running: live.running += 1
        case .waiting: live.waiting += 1
        case .newResult: unread += 1
        }
    }
}

extension TaskActivityPresentation {
    /// The wait the task dock titles "Waiting for you".
    var waitsForDecision: Bool {
        kind == .waitingForResource
            && request?.blockerSummary?.hasPrefix(RuntimeWorkspaceReviewWording.decisionPrefix) == true
    }

    /// What that wait asks. `TaskWaitingText` only knows tasks that stopped.
    var decisionText: String? { waitsForDecision ? blockerDetail : nil }
}

/// What the bar and the header say about the tasks of every workspace: one for
/// each window, which both read. The counts are computed outside the view
/// update, once for all workspaces, and published only when they differ: a
/// streaming task writes many times a second and must not redraw either.
///
/// `WorkspaceBarActivityFeed` keeps it up to date.
@MainActor
@Observable
final class WorkspaceBarActivityModel {
    private(set) var byWorkspace: [UUID: WorkspaceBarActivity] = [:]
    private(set) var total = WorkspaceBarActivity()
    /// The groups of the All tasks page. Nil while no page shows them: they
    /// read every task, and nothing else needs them.
    private(set) var allTasks: AllTasksContent?
    /// Nil until the first count: a number must not start at 0 and jump.
    private var taskCounts: [UUID: Int]?

    @ObservationIgnored private(set) var taskStore = SidebarTaskStore()
    @ObservationIgnored private let scheduler = SidebarTaskIndexRebuildScheduler()
    /// The latest live requests. A refresh that waits out its window reads
    /// these, not the ones of the change that scheduled it.
    @ObservationIgnored private var requests: [TaskTurnRequest] = []
    @ObservationIgnored private var allTasksViewers = 0

    /// How many tasks the board of a workspace has.
    func taskCount(in workspaceID: UUID) -> Int? {
        taskCounts.map { $0[workspaceID] ?? 0 }
    }

    /// Moves when a count can have moved. The requests are the few that have
    /// not ended, so a view can read this in its body.
    func version(requests: [TaskTurnRequest]) -> Int {
        requests.filter(\.isLive).reduce(into: taskStore.tasksVersion) { version, request in
            var hasher = Hasher()
            hasher.combine(request.id)
            hasher.combine(request.stateRawValue)
            hasher.combine(request.blockerSummary)
            version &+= hasher.finalize()
        }
    }

    func refresh(requests: [TaskTurnRequest]) {
        self.requests = requests
        rebuild()
    }

    func scheduleRefresh(requests: [TaskTurnRequest]) {
        self.requests = requests
        scheduler.schedule { [weak self] in self?.rebuild() }
    }

    func cancelScheduledRefresh() {
        scheduler.cancel()
    }

    /// For a window that goes back to the task sidebar, which has a store of
    /// its own. This one would go on reading every task after each change.
    func stop() {
        scheduler.cancel()
        taskStore = SidebarTaskStore()
        requests = []
        if !byWorkspace.isEmpty { byWorkspace = [:] }
        if !total.isEmpty { total = WorkspaceBarActivity() }
        if taskCounts != nil { taskCounts = nil }
        if allTasks != nil { allTasks = nil }
    }

    /// The page came on screen. Its groups are there before it is drawn, and
    /// follow each refresh until `hideAllTasks()`. Before the first refresh of
    /// the window there are no tasks yet, and a page must not say that.
    func showAllTasks() {
        allTasksViewers += 1
        if taskCounts != nil { rebuild() }
    }

    func hideAllTasks() {
        allTasksViewers = max(0, allTasksViewers - 1)
        if allTasksViewers == 0, allTasks != nil { allTasks = nil }
    }

    /// Skips the window of `scheduleRefresh`: for what the person just did on
    /// the page, and for a new day, which moves tasks and changes no task.
    func refreshAllTasks() {
        if allTasksViewers > 0, taskCounts != nil { rebuild() }
    }

    private func rebuild() {
        scheduler.noteRebuilt()
        let tasks = taskStore.tasks
        let owned = TaskActivityPresentation.requestsByOwner(
            requests: requests.filter(\.isLive),
            candidates: taskStore.rows(withTaskIDs:)
        )
        let activities = TaskActivityPresentation.resolveByOwner(tasks: tasks, owned: owned)
        let live = WorkspaceBarActivity.counts(tasks: tasks, activities: activities)
        if live.byWorkspace != byWorkspace { byWorkspace = live.byWorkspace }
        if live.total != total { total = live.total }
        let counts = Self.taskCounts(of: tasks)
        if counts != taskCounts { taskCounts = counts }
        guard allTasksViewers > 0 else { return }
        let page = AllTasksContent(tasks: tasks, activities: activities)
        if page != allTasks { allTasks = page }
    }

    /// The tasks on each board: the rule of `WorkspaceOverviewLatestTasks.total`.
    static func taskCounts(of tasks: [AgentTask]) -> [UUID: Int] {
        // By object first. There are far fewer workspaces than tasks, and each
        // read of a stored property costs.
        var counts: [ObjectIdentifier: (workspace: Workspace, tasks: Int)] = [:]
        for task in tasks where !TaskHygiene.isHiddenFromBoard(task) {
            guard let workspace = task.workspace else { continue }
            counts[ObjectIdentifier(workspace), default: (workspace, 0)].tasks += 1
        }
        return counts.values.reduce(into: [:]) { $0[$1.workspace.id, default: 0] += $1.tasks }
    }
}

// MARK: - Single tasks

extension WorkspaceBarActivityModel {
    /// What a task does or waits for. A `body` can read it: it reads the task
    /// and its requests, and no other task. The requests carry a portable ID
    /// that imported copies share, so every task with that ID takes part.
    func activity(of task: AgentTask, requests: [TaskTurnRequest]) -> TaskActivityPresentation? {
        let taskID = task.id
        let owned = TaskActivityPresentation.requestsByOwner(
            requests: requests.filter { $0.isLive && $0.taskID == taskID }
        ) { taskIDs in
            let rows = taskStore.rows(withTaskIDs: taskIDs)
            // The store learns about a new task a moment after it opens.
            return rows.contains { $0 === task } ? rows : rows + [task]
        }
        return TaskActivityPresentation.resolveByOwner(tasks: [task], owned: owned)[task.persistentModelID]
    }

    /// The rows of the task list. It reads every task of the workspace, so call
    /// it when the list opens and not in a `body`.
    func pickerEntries(in workspace: Workspace, requests: [TaskTurnRequest]) -> [WorkspaceTaskPickerEntry] {
        let workspaceID = workspace.id
        let tasks = taskStore.tasks.filter { $0.workspace?.id == workspaceID }
        let owned = TaskActivityPresentation.requestsByOwner(
            requests: requests.filter(\.isLive),
            candidates: taskStore.rows(withTaskIDs:)
        )
        return WorkspaceTaskPickerEntry.entries(
            from: tasks, activities: TaskActivityPresentation.resolveByOwner(tasks: tasks, owned: owned)
        )
    }

    func task(_ id: PersistentIdentifier) -> AgentTask? {
        taskStore.tasks.first { $0.persistentModelID == id }
    }

    /// In the order of the ids, without the tasks that are gone.
    func tasks(withIDs ids: [PersistentIdentifier]) -> [AgentTask] {
        guard !ids.isEmpty else { return [] }
        let wanted = Set(ids)
        let found = Dictionary(
            taskStore.tasks.lazy.filter { wanted.contains($0.persistentModelID) }.map { ($0.persistentModelID, $0) },
            uniquingKeysWith: { first, _ in first })
        return ids.compactMap { found[$0] }
    }
}
