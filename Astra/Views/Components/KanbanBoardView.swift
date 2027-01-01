import SwiftUI
import SwiftData
import ASTRAModels
import ASTRAPersistence
import ASTRACore

// MARK: - Kanban Category

enum KanbanCategory: String, CaseIterable, Identifiable, Hashable {
    case drafts = "Drafts"
    case queued = "Queued"
    case running = "Running"
    /// Anything that needs the user's eyeballs: pending-user prompts *and*
    /// agent-terminal statuses that haven't been triaged yet (completed,
    /// failed, cancelled, budget-exceeded). The old `needsReview` + `finished`
    /// lanes were two presentations of the same question — "does a human need
    /// to look at this?" — so they were merged into a single column.
    case review = "Review"
    case done = "Done"

    var id: String { rawValue }

    var displayTitle: String {
        switch self {
        case .done:
            return TaskPresentationState.closedColumnTitle
        case .drafts, .queued, .running, .review:
            return rawValue
        }
    }

    func includes(status: TaskStatus, isDone: Bool) -> Bool {
        switch self {
        case .drafts:
            return !isDone && status == .draft
        case .queued:
            return !isDone && status == .queued
        case .running:
            return !isDone && status == .running
        case .review:
            return !isDone && [.pendingUser, .completed, .failed, .cancelled, .budgetExceeded].contains(status)
        case .done:
            return isDone
        }
    }

    func includes(_ task: AgentTask) -> Bool {
        includes(status: task.status, isDone: task.isDone)
    }

    func sortedTasks(from tasks: [AgentTask]) -> [AgentTask] {
        switch self {
        case .queued:
            // `queuePosition` is 0 for effectively every task, and Swift's sort
            // is not stable, so ordering on it alone left this lane's order
            // unspecified and dependent on however the fetch happened to
            // return rows. The `updatedAt` tiebreaker makes it deterministic
            // and matches how every other lane orders equals.
            return tasks.sorted { lhs, rhs in
                lhs.queuePosition == rhs.queuePosition
                    ? lhs.updatedAt > rhs.updatedAt
                    : lhs.queuePosition < rhs.queuePosition
            }
        case .review:
            // Pending-user tasks are actively blocking the agent on a
            // question — surface them above passive terminal outcomes.
            return tasks.sorted { lhs, rhs in
                let lhsPending = lhs.status == .pendingUser
                let rhsPending = rhs.status == .pendingUser
                if lhsPending != rhsPending { return lhsPending }
                return lhs.updatedAt > rhs.updatedAt
            }
        default:
            return tasks.sorted { $0.updatedAt > $1.updatedAt }
        }
    }

    /// Keyboard shortcut character (1-5) for moving a task to this category via the
    /// card context menu. Maps to the lifecycle ordering of the board columns so a
    /// returning user can learn them positionally.
    var keyboardMoveShortcut: KeyEquivalent {
        switch self {
        case .drafts: return "1"
        case .queued: return "2"
        case .running: return "3"
        case .review: return "4"
        case .done: return "5"
        }
    }
}

enum KanbanBoardLayout {
    static let columnSpacing: CGFloat = 12
    static let outerPadding: CGFloat = 12

    /// The usual width of a column; the widths on a page keep its proportions.
    static func columnWidth(for category: KanbanCategory) -> CGFloat {
        switch category {
        case .review: return 380
        case .done: return 280
        case .drafts, .queued, .running: return 220
        }
    }
}

let kanbanBoardCoordinateSpace = "kanbanBoardCoordinateSpace"

/// Reference-held drag geometry avoids invalidating and remeasuring the board.
/// Drop targeting reads it imperatively.
@MainActor
final class KanbanDropGeometry {
    var columnFrames: [KanbanCategory: CGRect] = [:]
    /// The targets of a page for the columns it does not show.
    var trayFrames: [KanbanCategory: CGRect] = [:]
    var taskFrames: [UUID: CGRect] = [:]
    var utilityDropFrame: CGRect = .null
}

enum KanbanDropTarget: Equatable {
    case category(KanbanCategory)
    case discard
}

// MARK: - Kanban Board

struct KanbanBoardView: View {
    let tasks: [AgentTask]
    let onOpenTask: (AgentTask) -> Void
    let onDeleteTasks: ([AgentTask]) -> Void
    var onSetDoneState: ((AgentTask, Bool) -> Void)?
    /// Closes or reopens many tasks at once and returns the ones it changed.
    var onSetManyDone: (([AgentTask], Bool) -> [AgentTask])?
    /// Work that goes on in a task whose status does not say so.
    var activities: [PersistentIdentifier: TaskActivityPresentation] = [:]

    @Environment(\.modelContext) private var modelContext
    /// Not private so a hosted test can read the frames the board recorded.
    @State var dropGeometry = KanbanDropGeometry()

    private var boardCategories: [KanbanCategory] {
        // Drafts are in-composition plumbing, not delegated work — the board is
        // the supervision pipeline only (Queued → Running → Review → Done).
        // Draft-status tasks are also filtered out before they reach the board,
        // so the lane is dropped here to avoid an always-empty column.
        KanbanCategory.allCases.filter { $0 != .drafts }
    }

    private func applyDrop(category: KanbanCategory, idString: String) {
        guard let uuid = UUID(uuidString: idString) else {
            AppLogger.warning("Kanban drop rejected: invalid task id \(idString)", category: "UI")
            return
        }
        guard let task = tasks.first(where: { $0.id == uuid }) else {
            AppLogger.warning("Kanban drop rejected: task \(uuid.uuidString) not found", category: "UI")
            return
        }
        // Don't allow moving running tasks
        guard task.status != .running else {
            AppLogger.info("Kanban drop ignored: running task \(task.id.uuidString)", category: "UI")
            return
        }

        let previousStatus = task.status
        let wasDone = task.isDone
        let (nextStatus, nextDone) = resolvedDropState(for: task, into: category)

        guard previousStatus != nextStatus || wasDone != nextDone else {
            AppLogger.info(
                "Kanban drop ignored: task \(task.id.uuidString) already matches \(category.rawValue)",
                category: "UI"
            )
            return
        }

        if previousStatus == nextStatus, wasDone != nextDone, let onSetDoneState {
            onSetDoneState(task, nextDone)
            AppLogger.info(
                "Kanban drop delegated task=\(task.id.uuidString) target=\(category.rawValue) done=\(wasDone)->\(nextDone)",
                category: "UI"
            )
            return
        }

        withAnimation(.easeInOut(duration: 0.2)) {
            TaskStateMachine.setFromBoardMove(task, to: nextStatus, modelContext: modelContext)
            task.isDone = nextDone
            WorkspacePersistenceCoordinator.saveAndAutoExport(workspace: task.workspace, modelContext: modelContext)
            AppLogger.info(
                "Kanban drop applied task=\(task.id.uuidString) target=\(category.rawValue) status=\(previousStatus.rawValue)->\(task.status.rawValue) done=\(wasDone)->\(task.isDone)",
                category: "UI"
            )
        }
    }

    private func resolvedDropState(for task: AgentTask, into category: KanbanCategory) -> (TaskStatus, Bool) {
        var nextStatus = task.status
        var nextDone = task.isDone

        switch category {
        case .drafts:
            nextStatus = .draft
            nextDone = false
        case .queued:
            nextStatus = .queued
            nextDone = false
        case .running:
            // Running is read-only: the agent owns this lane.
            // Keep current status so isActionableDropTarget rejects the drop.
            nextDone = false
        case .review:
            // Review keeps the card's current status (pendingUser, completed,
            // failed, cancelled, budgetExceeded) and just clears the archive
            // flag. Practically this means: dropping a Closed card into Review
            // un-archives it; dropping an active card in here is rejected by
            // the filter and handled as a no-op.
            nextDone = false
        case .done:
            nextDone = true
        }

        return (nextStatus, nextDone)
    }

    private func isActionableDropTarget(_ category: KanbanCategory, for task: AgentTask) -> Bool {
        let (nextStatus, nextDone) = resolvedDropState(for: task, into: category)
        guard task.status != nextStatus || task.isDone != nextDone else { return false }
        return category.includes(status: nextStatus, isDone: nextDone)
    }

    private func availableMoveCategories(for task: AgentTask) -> [KanbanCategory] {
        boardCategories.filter { isActionableDropTarget($0, for: task) }
    }

    private func moveTask(_ task: AgentTask, to category: KanbanCategory) {
        guard isActionableDropTarget(category, for: task) else { return }
        applyDrop(category: category, idString: task.id.uuidString)
    }

    var body: some View {
        KanbanBoardPage(
            tasks: tasks,
            activities: activities,
            onOpenTask: onOpenTask,
            onDeleteTasks: onDeleteTasks,
            onSetManyDone: onSetManyDone,
            moveTargets: availableMoveCategories,
            onMoveTask: moveTask,
            dropGeometry: dropGeometry
        )
    }
}
