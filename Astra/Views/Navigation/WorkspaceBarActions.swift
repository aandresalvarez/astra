import AppKit
import SwiftUI
import ASTRAModels

/// What the bar can ask for. The view decides nothing: every action goes to
/// the owner of the selection, the order or the workspace.
struct WorkspaceBarActions {
    var search: () -> Void = {}
    var openAllTasks: () -> Void = {}
    var openAllCapabilities: () -> Void = {}
    var newWorkspace: () -> Void = {}
    var importWorkspace: () -> Void = {}
    /// Makes a narrow bar wide again. Without it the narrow bar has no button
    /// for that.
    var showNames: (() -> Void)?
    var setSortMode: (WorkspaceSidebarSortMode) -> Void = { _ in }
    var setOthersOpen: (Bool) -> Void = { _ in }
    var setArchivedOpen: (Bool) -> Void = { _ in }
    /// Drops the first workspace on the second one, in the manual order.
    var move: (UUID, UUID) -> Void = { _, _ in }

    var open: (Workspace) -> Void = { _ in }
    var newTask: (Workspace) -> Void = { _ in }
    /// Opens the Apps page. Only for a workspace without apps: one that has
    /// them shows the page in its header.
    var openApps: ((Workspace) -> Void)?
    var workspacesWithApps: Set<UUID> = []
    var editDetails: ((Workspace) -> Void)?
    var toggleStarred: (Workspace) -> Void = { _ in }
    var rename: (Workspace) -> Void = { _ in }
    /// Opens the letters and the color of its tile. Nil hides the item.
    var changeTile: ((Workspace) -> Void)?
    /// Asks first when something stops; see `WorkspaceArchiveModel`.
    var archive: (Workspace) -> Void = { _ in }
    var restore: (Workspace) -> Void = { _ in }
    /// Asks first, always.
    var deleteForever: (Workspace) -> Void = { _ in }
}

/// The actions of one workspace. The context menu of a row and the button on
/// the selected row show the same ones. An archived workspace has only the two
/// ways on, and its folder.
struct WorkspaceBarOptionsMenu: View {
    let workspace: Workspace
    let actions: WorkspaceBarActions

    var body: some View {
        // "Delete forever" is one of its actions.
        if !workspace.isLive { EmptyView() } else if workspace.isArchived { archivedItems } else { items }
    }

    @ViewBuilder
    private var archivedItems: some View {
        Button { actions.restore(workspace) } label: {
            Label(WorkspaceArchiveWords.restore, systemImage: WorkspaceArchiveWords.restoreSymbol)
        }
        finderItem
        MenuDivider()
        Button(role: .destructive) { actions.deleteForever(workspace) } label: {
            Label(WorkspaceArchiveWords.askToDeleteForever, systemImage: WorkspaceArchiveWords.deleteSymbol)
        }
    }

    @ViewBuilder
    private var finderItem: some View {
        if let url = WorkspaceFinderDestination.url(for: workspace.primaryPath) {
            Button { NSWorkspace.shared.open(url) } label: { Label("Open in Finder", systemImage: "folder") }
        }
    }

    @ViewBuilder
    private var items: some View {
        Button { actions.newTask(workspace) } label: { Label("New task", systemImage: "square.and.pencil") }
        finderItem
        MenuDivider()
        if let openApps = actions.openApps, !actions.workspacesWithApps.contains(workspace.id) {
            Button { openApps(workspace) } label: {
                Label(WorkspaceSection.apps.title, systemImage: WorkspaceSection.apps.symbolName)
            }
        }
        if let editDetails = actions.editDetails {
            Button { editDetails(workspace) } label: { Label("Edit details…", systemImage: "info.circle") }
        }
        Button { actions.toggleStarred(workspace) } label: {
            Label(workspace.isStarred ? "Remove star" : "Add star",
                  systemImage: workspace.isStarred ? "star.slash" : "star")
        }
        Button { actions.rename(workspace) } label: { Label("Rename…", systemImage: "pencil") }
        if let changeTile = actions.changeTile {
            Button { changeTile(workspace) } label: {
                Label("Change letters and color", systemImage: "paintpalette")
            }
        }
        MenuDivider()
        Button { actions.archive(workspace) } label: {
            Label(WorkspaceArchiveWords.archiveWorkspace, systemImage: WorkspaceArchiveWords.archiveSymbol)
        }
    }
}

/// Starts a task in the selected workspace. A task belongs to its workspace, so
/// the button is here and not beside the name of another task.
struct WorkspaceBarNewTaskButton: View {
    let workspace: Workspace
    let actions: WorkspaceBarActions

    var body: some View {
        Button { actions.newTask(workspace) } label: { WorkspaceBarRowIcon(symbolName: "square.and.pencil") }
            .buttonStyle(.plain)
            .help("New task in \(workspace.name) (⌘N)")
            .accessibilityLabel("New task in \(workspace.name)")
    }
}

/// The icon of a button on the selected row.
struct WorkspaceBarRowIcon: View {
    let symbolName: String

    static let width: CGFloat = 26

    @State private var isHovered = false

    var body: some View {
        Image(systemName: symbolName)
            .font(Stanford.ui(13, weight: .semibold))
            .foregroundStyle(isHovered ? Stanford.workspaceFrameText : Stanford.workspaceFrameSecondaryText)
            .frame(width: Self.width, height: Self.width)
            .contentShape(Rectangle())
            .onHover { isHovered = $0 }
    }
}

/// The visible way to the actions of the selected workspace.
struct WorkspaceBarOptionsButton: View {
    let workspace: Workspace
    let actions: WorkspaceBarActions

    var body: some View {
        if workspace.isLive { menu }
    }

    private var menu: some View {
        AppMenu(name: "Options for \(workspace.name)") {
            WorkspaceBarOptionsMenu(workspace: workspace, actions: actions)
        } label: {
            WorkspaceBarRowIcon(symbolName: "ellipsis")
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Options for \(workspace.name)")
        .accessibilityLabel("Options for \(workspace.name)")
    }
}

/// The + of the bar: it adds a workspace, and it orders the list.
struct WorkspaceBarAddMenu: View {
    let sortMode: WorkspaceSidebarSortMode
    let canSort: Bool
    var isNarrow = false
    let actions: WorkspaceBarActions

    var body: some View {
        // A narrow bar is at the edge of the window, and the menu opens over the page.
        AppMenu(name: "Add or sort workspaces", edge: isNarrow ? .trailing : .bottom) {
            Button(action: actions.newWorkspace) { Label("New workspace…", systemImage: "plus") }
            Button(action: actions.importWorkspace) { Label("Import workspace…", systemImage: "square.and.arrow.down") }
            if canSort {
                MenuDivider()
                MenuChoices(
                    title: "Sort by", selection: Binding(get: { sortMode }, set: actions.setSortMode),
                    values: WorkspaceSidebarSortMode.allCases, systemImage: \.systemImage, name: \.title
                )
            }
        } label: {
            WorkspaceBarIcon(symbolName: "plus")
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(canSort ? "Add or sort workspaces" : "Add a workspace")
        .accessibilityLabel(canSort ? "Add or sort workspaces" : "Add a workspace")
    }
}
