import SwiftData
import SwiftUI
import ASTRAModels

/// The board of a workspace, over the whole page. The composer below it belongs
/// to `WorkspaceComposerPage`.
struct WorkspaceTasksPageBoard: View {
    let onOpenTask: (AgentTask) -> Void
    let onDeleteTask: (AgentTask) -> Void
    var onSetDoneState: ((AgentTask, Bool) -> Void)?

    @Query private var tasks: [AgentTask]

    init(
        workspace: Workspace,
        onOpenTask: @escaping (AgentTask) -> Void,
        onDeleteTask: @escaping (AgentTask) -> Void,
        onSetDoneState: ((AgentTask, Bool) -> Void)?
    ) {
        self.onOpenTask = onOpenTask
        self.onDeleteTask = onDeleteTask
        self.onSetDoneState = onSetDoneState
        _tasks = WorkspacePageQueries.tasks(of: workspace)
    }

    var body: some View {
        KanbanBoardView(
            tasks: WorkspaceTasksPageContent.boardTasks(tasks),
            onOpenTask: onOpenTask,
            onDeleteTask: onDeleteTask,
            onSetDoneState: onSetDoneState,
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

    /// A card is delegated work, so a draft gets one when it is sent.
    static func boardTasks(_ tasks: [AgentTask]) -> [AgentTask] {
        tasks.filter { !TaskHygiene.isHiddenFromBoard($0) }
    }
}
