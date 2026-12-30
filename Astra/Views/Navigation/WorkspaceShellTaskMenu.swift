import SwiftUI
import ASTRAModels

/// What the open task's "…" menu offers besides its own items. The task sidebar
/// had these; the workspace bar has no rows for tasks. Same conditions as there.
@MainActor
struct WorkspaceShellTaskMenu {
    enum Item: Equatable {
        case rename
        case pin
        case unpin
        case close
        case runNow
        case cancel
        case cancelQueuedMessage
        case retry
        case delete
    }

    let items: [Item]
    /// A saved conversation has no menu of its own to add these to.
    var isForConversation = false
    let perform: (Item) -> Void

    /// `delete` is not here: it closes the menu, after the task's own items.
    static func items(
        status: TaskStatus,
        isDone: Bool,
        isPinned: Bool,
        activity: TaskActivityPresentation?,
        canRename: Bool = true
    ) -> [Item] {
        var items: [Item] = canRename ? [.rename] : []
        items.append(isPinned ? .unpin : .pin)
        // The row has a button for a finished task. The menu has the other
        // cases, such as a task that asks for input, so both never show at once.
        if status != .running, !isDone,
           !WorkspaceHeaderTask.canClose(status: status, isDone: isDone, activity: activity) {
            items.append(.close)
        }
        if status == .queued { items.append(.runNow) }
        if status == .running { items.append(.cancel) }
        if activity?.cancellableQueuedRequest != nil { items.append(.cancelQueuedMessage) }
        // A message that waits runs the task again by itself.
        if [.failed, .cancelled, .budgetExceeded].contains(status), (activity?.kind ?? .idle) == .idle {
            items.append(.retry)
        }
        return items
    }
}

extension WorkspaceShellTaskMenu.Item {
    var title: String {
        switch self {
        case .rename: "Rename…"
        case .pin: "Pin"
        case .unpin: "Unpin"
        case .close: TaskPresentationState.closeTaskActionTitle
        case .runNow: "Run Now"
        case .cancel: "Cancel"
        case .cancelQueuedMessage: "Cancel Queued Message"
        case .retry: "Retry"
        case .delete: "Delete"
        }
    }

    var symbolName: String {
        switch self {
        case .rename: "pencil"
        case .pin: "pin"
        case .unpin: "pin.slash"
        case .close: "checkmark.circle"
        case .runNow: "play.fill"
        case .cancel: "stop.circle"
        case .cancelQueuedMessage: "xmark.circle"
        case .retry: "arrow.clockwise"
        case .delete: "trash"
        }
    }
}

extension WorkspaceShellHeaderActions {
    func taskMenu(
        for task: AgentTask,
        activity: TaskActivityPresentation?,
        rename: (() -> Void)?,
        togglePinned: @escaping (AgentTask) -> Void
    ) -> WorkspaceShellTaskMenu {
        let queuedRequestID = activity?.cancellableQueuedRequest?.id
        return WorkspaceShellTaskMenu(
            items: WorkspaceShellTaskMenu.items(
                status: task.status, isDone: task.isDone, isPinned: task.isPinned,
                activity: activity, canRename: rename != nil
            ),
            isForConversation: task.status == .draft
        ) { item in
            switch item {
            case .rename: rename?()
            case .pin, .unpin: togglePinned(task)
            case .close: toggleTaskDone(task)
            case .runNow: runTask(task)
            case .cancel: cancelTask(task)
            case .cancelQueuedMessage: if let queuedRequestID { cancelQueuedMessage(task, queuedRequestID) }
            case .retry: retryTask(task)
            case .delete: deleteTask(task)
            }
        }
    }
}

private struct WorkspaceShellTaskMenuKey: EnvironmentKey {
    static var defaultValue: WorkspaceShellTaskMenu? { nil }
}

extension EnvironmentValues {
    var workspaceShellTaskMenu: WorkspaceShellTaskMenu? {
        get { self[WorkspaceShellTaskMenuKey.self] }
        set { self[WorkspaceShellTaskMenuKey.self] = newValue }
    }
}

/// One end of the task's "…" menu. It shows nothing where nobody offers a menu,
/// which is every window without workspace navigation.
struct WorkspaceShellTaskMenuItems: View {
    enum Place { case first, last }

    let place: Place
    @Environment(\.workspaceShellTaskMenu) private var menu

    var body: some View {
        if let menu {
            switch place {
            case .first:
                Section {
                    ForEach(menu.items, id: \.self) { item in button(item, menu) }
                }
            case .last:
                Section { button(.delete, menu) }
            }
        }
    }

    private func button(_ item: WorkspaceShellTaskMenu.Item, _ menu: WorkspaceShellTaskMenu) -> some View {
        Button(role: item == .delete ? .destructive : nil) { menu.perform(item) } label: {
            Label(item.title, systemImage: item.symbolName)
        }
    }
}

/// The "…" button of a task that sends no controls of its own: a saved
/// conversation that is not a task yet.
struct WorkspaceShellTaskMenuButton: View {
    var body: some View {
        Menu {
            WorkspaceShellTaskMenuItems(place: .first)
            WorkspaceShellTaskMenuItems(place: .last)
        } label: {
            Image(systemName: "ellipsis").font(Stanford.ui(13, weight: .semibold))
        }
        .menuStyle(.button)
        .buttonStyle(.borderless)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("More actions")
        .accessibilityLabel("More actions")
    }
}
