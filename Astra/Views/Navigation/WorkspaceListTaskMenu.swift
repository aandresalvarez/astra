import Observation
import SwiftData
import SwiftUI
import ASTRAModels
import ASTRAPersistence

/// The "…" menu of the open task, for a task in a list: a row of All tasks and a
/// card of the board.
@MainActor
struct WorkspaceListTaskMenu {
    let actions: WorkspaceShellHeaderActions
    let activityModel: WorkspaceBarActivityModel

    /// Nil where nothing may change: the task is gone, or its workspace is in
    /// the archive.
    func menu(for task: AgentTask, rename: @escaping () -> Void) -> WorkspaceShellTaskMenu? {
        guard task.isLive else { return nil }
        if let workspace = task.workspace, !workspace.isLive || workspace.isArchived { return nil }
        // A list pins with its own item, which also moves the row.
        return actions.taskMenu(
            for: task, activity: activityModel.activity(of: task), rename: rename,
            hasDoneButton: false, togglePinned: { _ in }
        )
    }
}

private struct WorkspaceListTaskMenuKey: EnvironmentKey {
    static var defaultValue: WorkspaceListTaskMenu? { nil }
}

extension EnvironmentValues {
    var workspaceListTaskMenu: WorkspaceListTaskMenu? {
        get { self[WorkspaceListTaskMenuKey.self] }
        set { self[WorkspaceListTaskMenuKey.self] = newValue }
    }
}

/// What the menu of a list offers after its own items. It is a view of its own:
/// it reads the task when the menu opens, and the row does not follow the task.
struct WorkspaceListTaskMenuItems: View {
    let task: () -> AgentTask?
    /// What the list has itself. `delete` is never here, because a list asks first.
    let leavingOut: Set<WorkspaceShellTaskMenu.Item>
    let rename: (AgentTask) -> Void

    @Environment(\.workspaceListTaskMenu) private var menu

    var body: some View {
        if let task = task(), let menu = menu?.menu(for: task, rename: { rename(task) }) {
            MenuDivider()
            ForEach(menu.items.filter { !leavingOut.contains($0) }, id: \.self) { menu.button($0) }
        }
    }
}

/// The task that gets another name, and the name so far.
@MainActor
@Observable
final class TaskRenaming {
    fileprivate(set) var task: AgentTask?
    fileprivate var name = ""

    func begin(_ task: AgentTask) {
        name = task.title
        self.task = task
    }

    /// False when there is nothing to save.
    @discardableResult
    static func rename(_ task: AgentTask, to text: String, in context: ModelContext) -> Bool {
        guard task.isLive, let title = WorkspaceHeaderTask.renamed(from: task.title, to: text) else { return false }
        task.title = title
        task.updatedAt = Date()
        WorkspacePersistenceCoordinator.saveAndAutoExport(workspace: task.workspace, modelContext: context)
        return true
    }
}

/// The question of a list. The header has its own, which closes with its task.
struct TaskRenameAlert: ViewModifier {
    let renaming: TaskRenaming
    var onRename: () -> Void = {}
    @Environment(\.modelContext) private var modelContext

    func body(content: Content) -> some View {
        @Bindable var renaming = renaming
        content.appAlert(item: $renaming.task) { task in
            AppAlert("Rename task", "Enter a new name for this task.", field: .init(name: "Task name", text: $renaming.name)) {
                AppAlertButton.cancel
                AppAlertButton("Rename") {
                    if TaskRenaming.rename(task, to: renaming.name, in: modelContext) { onRename() }
                }
            }
        }
    }
}
