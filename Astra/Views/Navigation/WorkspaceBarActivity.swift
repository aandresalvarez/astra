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

extension WorkspaceBarActivity {
    /// The counts of every workspace, in one pass over the tasks the bar
    /// already holds. A workspace with nothing to say has no entry.
    ///
    /// Running, waiting and unread follow `SidebarTaskIndex`. A task needs the
    /// person when its status says so, or when its saved message waits for
    /// their decision. Each task joins one of the first three counts: one that
    /// asked and is running again no longer asks.
    static func byWorkspace(
        tasks: [AgentTask],
        activities: [PersistentIdentifier: TaskActivityPresentation]
    ) -> [UUID: WorkspaceBarActivity] {
        var result: [UUID: WorkspaceBarActivity] = [:]
        for task in tasks {
            let activity = activities[task.persistentModelID]
            // Most tasks are quiet. Leave them before the relationship is read.
            guard activity != nil || task.status == .pendingUser || task.unreadAt != nil else { continue }
            let own = Self(task: task, activity: activity)
            guard !own.isEmpty, let workspaceID = task.workspace?.id else { continue }
            result[workspaceID] = (result[workspaceID] ?? Self()) + own
        }
        return result
    }

    private init(task: AgentTask, activity: TaskActivityPresentation?) {
        if let activity, activity.isRunning {
            // A closed task counts only while a message sent to it runs.
            live.running = !task.isDone || activity.request != nil ? 1 : 0
        } else if let activity, activity.isWaiting {
            if activity.waitsForDecision { needsYou = 1 } else { live.waiting = 1 }
        } else if task.status == .pendingUser, !task.isDone {
            needsYou = 1
        }
        // The question already asks for the person; a dot would say it twice.
        unread = needsYou == 0 && SidebarTaskIndex.isUnreadTask(task) ? 1 : 0
    }
}

private extension TaskActivityPresentation {
    /// The wait the task dock titles "Waiting for you".
    var waitsForDecision: Bool {
        kind == .waitingForResource
            && request?.blockerSummary?.hasPrefix(RuntimeWorkspaceReviewWording.decisionPrefix) == true
    }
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
    /// Nil until the first count: a number must not start at 0 and jump.
    private var taskCounts: [UUID: Int]?

    @ObservationIgnored private(set) var taskStore = SidebarTaskStore()
    @ObservationIgnored private let scheduler = SidebarTaskIndexRebuildScheduler()
    /// The latest live requests. A refresh that waits out its window reads
    /// these, not the ones of the change that scheduled it.
    @ObservationIgnored private var requests: [TaskTurnRequest] = []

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
        if taskCounts != nil { taskCounts = nil }
    }

    private func rebuild() {
        scheduler.noteRebuilt()
        let tasks = taskStore.tasks
        let owned = TaskActivityPresentation.requestsByOwner(
            requests: requests.filter(\.isLive),
            candidates: taskStore.rows(withTaskIDs:)
        )
        let rebuilt = WorkspaceBarActivity.byWorkspace(
            tasks: tasks,
            activities: TaskActivityPresentation.resolveByOwner(tasks: tasks, owned: owned)
        )
        if rebuilt != byWorkspace { byWorkspace = rebuilt }
        let counts = Self.taskCounts(of: tasks)
        if counts != taskCounts { taskCounts = counts }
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
}
