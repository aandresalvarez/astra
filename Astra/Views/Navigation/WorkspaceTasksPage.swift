import SwiftData
import SwiftUI
import ASTRAModels

/// The board of a workspace, over the whole page. The composer below it belongs
/// to `WorkspaceComposerPage`.
struct WorkspaceTasksPageBoard: View {
    let onOpenTask: (AgentTask) -> Void
    let onDeleteTask: (AgentTask) -> Void
    var onSetDoneState: ((AgentTask, Bool) -> Void)?
    /// Closes or reopens many tasks at once and returns the ones it changed.
    /// Without it the board does not offer "Close all".
    var onSetManyDone: (([AgentTask], Bool) -> [AgentTask])?

    @Query private var tasks: [AgentTask]
    @Query private var turnRequests: [TaskTurnRequest]

    init(
        workspace: Workspace,
        onOpenTask: @escaping (AgentTask) -> Void,
        onDeleteTask: @escaping (AgentTask) -> Void,
        onSetDoneState: ((AgentTask, Bool) -> Void)?,
        onSetManyDone: (([AgentTask], Bool) -> [AgentTask])? = nil
    ) {
        self.onOpenTask = onOpenTask
        self.onDeleteTask = onDeleteTask
        self.onSetDoneState = onSetDoneState
        self.onSetManyDone = onSetManyDone
        _tasks = WorkspacePageQueries.tasks(of: workspace)
        _turnRequests = WorkspaceBarActivityFeed.liveRequests()
    }

    var body: some View {
        KanbanBoardView(
            tasks: WorkspaceTasksPageContent.boardTasks(tasks),
            onOpenTask: onOpenTask,
            onDeleteTask: onDeleteTask,
            onSetDoneState: onSetDoneState,
            onSetManyDone: onSetManyDone,
            activities: WorkspaceTasksPageContent.activities(of: tasks, requests: turnRequests),
            fillsPage: true
        )
        // The board has its own scroll views, one per column and one across. It
        // gets a real height here, so that each column scrolls inside the page.
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding(.horizontal, WorkspaceTasksPageContent.boardMargin)
        .padding(.top, WorkspaceTasksPageContent.boardMargin)
    }
}

enum WorkspaceTasksPageContent {
    /// With the board's own padding this is a 20 pt margin.
    static let boardMargin = 20 - KanbanBoardLayout.outerPadding

    /// A card is delegated work, so a draft gets one when it is sent. A run of
    /// a routine has none when its answer is in the task that grows.
    static func boardTasks(_ tasks: [AgentTask]) -> [AgentTask] {
        let merged = RoutineMergedRuns(in: tasks)
        return tasks.filter { !TaskHygiene.isHiddenFromBoard($0) && !merged.contains($0) }
    }

    /// Messages that wait to run, or run now. A finished task with one is about
    /// to work again, so the board neither folds nor closes it.
    static func activities(
        of tasks: [AgentTask], requests: [TaskTurnRequest]
    ) -> [PersistentIdentifier: TaskActivityPresentation] {
        guard !requests.isEmpty else { return [:] }
        return TaskActivityPresentation.resolveByOwner(tasks: tasks, requests: requests)
    }
}
