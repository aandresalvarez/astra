import Foundation
import SwiftData
import ASTRAModels

/// One row of "Latest tasks".
@MainActor
struct WorkspaceOverviewTaskRow: Identifiable, Equatable {
    let id: UUID
    let title: String
    let state: WorkspaceHeaderTaskState
    let isUnread: Bool
    /// False for a draft: "Latest tasks" is the only list that shows it.
    var isOnBoard = true
}

/// "Latest tasks": the rows, and how many tasks the board has in total.
@MainActor
struct WorkspaceOverviewLatestTasks: Equatable {
    static let limit = 4

    private(set) var rows: [WorkspaceOverviewTaskRow] = []
    private(set) var total = 0

    /// The link opens the board, so it counts what the board shows. `nil` when
    /// all of that is already here: a link must not promise more.
    var seeAllTitle: String? {
        total > rows.filter(\.isOnBoard).count ? "See all \(total)" : nil
    }

    init(rows: [WorkspaceOverviewTaskRow], total: Int) {
        self.rows = rows
        self.total = total
    }

    /// The tasks on the board and saved conversations where something happened
    /// last, those that wait for the person first. One pass that reads each
    /// task once: a workspace can have hundreds, and reading models inside a
    /// sort's comparison costs more than the sort.
    ///
    /// In an archived workspace nothing waits, so the order is only by date.
    init(
        tasks: [AgentTask], stops: [PersistentIdentifier: CapabilityStop] = [:],
        waits: TaskPageWaits = TaskPageWaits(), isArchived: Bool = false
    ) {
        var latest: [Candidate] = []
        let merged = RoutineMergedRuns(in: tasks)
        for task in tasks where !merged.contains(task) {
            if !TaskHygiene.isHiddenFromBoard(task) {
                total += 1
            } else if !Self.isSavedConversation(task) {
                continue
            }
            let stop = task.status == .failed ? stops[task.persistentModelID] : nil
            let wait = waits.wait(of: task)
            let candidate = Candidate(
                task: task,
                stop: stop,
                wait: wait,
                needsPerson: !isArchived && (task.status == .pendingUser || stop != nil || wait != nil) && !task.isDone,
                lastActivity: TaskLastActivity.date(of: task)
            )
            let place = latest.firstIndex { candidate.comes(before: $0) } ?? latest.endIndex
            guard place < Self.limit else { continue }
            latest.insert(candidate, at: place)
            if latest.count > Self.limit { latest.removeLast() }
        }
        rows = latest.map {
            WorkspaceOverviewTaskRow(task: $0.task, stop: $0.stop, wait: $0.wait, isArchived: isArchived)
        }
    }

    /// A conversation that is not a task yet. No page lists it, so without a
    /// row here a person could not go back to it.
    private static func isSavedConversation(_ task: AgentTask) -> Bool {
        task.status == .draft && !task.isDone && !task.draftMessages.isEmpty
    }

    private struct Candidate {
        let task: AgentTask
        let stop: CapabilityStop?
        let wait: TaskPageWait?
        let needsPerson: Bool
        let lastActivity: Date

        func comes(before other: Candidate) -> Bool {
            if needsPerson != other.needsPerson { return needsPerson }
            if lastActivity != other.lastActivity { return lastActivity > other.lastActivity }
            // Equal dates must not let the order change between two renders.
            return task.id.uuidString < other.task.id.uuidString
        }
    }
}

extension WorkspaceOverviewTaskRow {
    init(task: AgentTask, stop: CapabilityStop? = nil, wait: TaskPageWait? = nil, isArchived: Bool = false) {
        let state = WorkspaceHeaderTaskState.resolve(status: task.status, isDone: task.isDone, stop: stop, wait: wait)
        self.init(
            id: task.id,
            title: KanbanTaskCardView.displayTitle(for: task.title),
            state: isArchived ? state.asRecord : state,
            isUnread: !isArchived && stop == nil && wait == nil && NewResultDot.isShown(for: task),
            isOnBoard: !TaskHygiene.isHiddenFromBoard(task)
        )
    }
}

extension NewResultDot {
    /// A question is not a result: "Needs input" and the bar's own mark say
    /// that already, and more exactly than a dot.
    static func isShown(for task: AgentTask) -> Bool {
        task.status != .pendingUser && TaskReadStateService.isUnreadTask(task)
    }
}
