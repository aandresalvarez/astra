import SwiftUI
import SwiftData
import ASTRACore
import ASTRAModels
import ASTRAPersistence

/// The workspace bar with its data. It takes the place of
/// `TaskSidebarContainerView` when the window shows workspace navigation, and
/// keeps its names for the closures both have.
///
/// The window has a query for workspaces, which have a relationship to tasks, so
/// it builds the bar again for each piece of a streamed answer. The bar is
/// therefore compared by what it shows. It also takes the selection as a value:
/// a binding made of closures runs the view that holds it at every update of
/// the window.
struct WorkspaceBarContainerView: View, Equatable {
    @Query private var apps: [WorkspaceApp]

    @Environment(\.modelContext) private var modelContext
    @StateObject private var preferences = WorkspaceBarPreferences()

    let appUpdateController: AppUpdateController
    /// The one of the window. The header reads it too.
    let activityModel: WorkspaceBarActivityModel
    /// The ones that are not deleted.
    let workspaces: [Workspace]
    let selectedWorkspace: Workspace?
    /// The page over all workspaces that is open. `selectedWorkspace` stays the
    /// one the window goes back to.
    var globalPage: WorkspaceGlobalPage?
    var isNarrow = false
    /// Makes a narrow bar wide again.
    var onShowNames: (() -> Void)?
    let onOpenWorkspace: (Workspace) -> Void
    let onSearch: () -> Void
    var onOpenAllTasks: () -> Void = {}
    var onOpenAllCapabilities: () -> Void = {}
    let onNewWorkspace: () -> Void
    let onImportWorkspace: () -> Void
    let onNewTask: (Workspace?) -> Void
    var onOpenWorkspaceConfiguration: ((Workspace) -> Void)?
    var onOpenApps: ((Workspace) -> Void)?
    var onEditWorkspace: ((Workspace) -> Void)?
    var onShowConfigure: (() -> Void)?
    var onRenameWorkspace: ((Workspace) -> Void)?
    /// Opens the letters and the color of the tile. Nil: the menu has no item
    /// for them.
    var onChangeTile: ((Workspace) -> Void)?
    /// Archive, restore and delete, with their note at the bottom of the bar.
    var archive: WorkspaceArchiveModel?

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.selectedWorkspace === rhs.selectedWorkspace && lhs.isNarrow == rhs.isNarrow
            && lhs.globalPage == rhs.globalPage
            && lhs.workspaces.elementsEqual(rhs.workspaces, by: ===)
    }

    var body: some View {
        let activity = activityModel.byWorkspace
        let selectedID = selectedWorkspace?.id
        // An archived workspace is read, not used.
        let isArchived = WorkspaceArchiveScope.isArchived(selectedWorkspace)
        let usedID = isArchived ? nil : selectedID
        WorkspaceBarView(
            list: WorkspaceBarList(
                // A workspace that was just deleted can still be in the list of
                // the parent, and its values can no longer be read.
                ordered: preferences.ordered(workspaces.filter(\.isLive)),
                selectedID: selectedID,
                isOthersOpen: preferences.isOthersOpen,
                isArchivedOpen: preferences.isArchivedOpen,
                isNarrow: isNarrow,
                activity: activity
            ),
            activity: activity,
            selectedID: selectedID,
            total: activityModel.total,
            globalPage: globalPage,
            isNarrow: isNarrow,
            sortMode: preferences.sortMode,
            archive: archive,
            actions: actions
        ) {
            WorkspaceBarFooter(
                appUpdateController: appUpdateController,
                isNarrow: isNarrow,
                // It opens the configuration of the selected workspace.
                onShowConfigure: isArchived ? nil : onShowConfigure
            )
        }
        .navigationTitle(selectedWorkspace?.name ?? "ASTRA")
        .onAppear {
            preferences.reload()
            preferences.recordUse(of: usedID, workspaces: workspaces)
        }
        .onChange(of: usedID) {
            preferences.recordUse(of: usedID, workspaces: workspaces)
        }
        // A new name changes no task, which is all the feed watches.
        .onChange(of: globalPage == .allTasks ? workspaces.filter(\.isLive).map(\.name) : []) {
            activityModel.refreshAllTasks()
        }
        .background { WorkspaceBarActivityFeed(model: activityModel) }
    }

    private var actions: WorkspaceBarActions {
        WorkspaceBarActions(
            search: onSearch,
            openAllTasks: onOpenAllTasks,
            openAllCapabilities: onOpenAllCapabilities,
            newWorkspace: onNewWorkspace,
            importWorkspace: onImportWorkspace,
            showNames: onShowNames,
            setSortMode: { preferences.setSortMode($0, workspaces: workspaces) },
            setOthersOpen: preferences.setOthersOpen,
            setArchivedOpen: preferences.setArchivedOpen,
            move: { preferences.move($0, onto: $1, workspaces: workspaces) },
            open: onOpenWorkspace,
            newTask: { onNewTask($0) },
            openConfiguration: onOpenWorkspaceConfiguration,
            openApps: onOpenApps,
            workspacesWithApps: Set(apps.map(\.workspaceID)),
            editDetails: onEditWorkspace,
            toggleStarred: toggleStarred,
            rename: { onRenameWorkspace?($0) },
            changeTile: onChangeTile,
            archive: { archive?.requestArchive($0) },
            restore: { archive?.restore($0) },
            deleteForever: { archive?.requestDeleteForever($0) }
        )
    }

    private func toggleStarred(_ workspace: Workspace) {
        workspace.isStarred.toggle()
        workspace.updatedAt = Date()
        WorkspacePersistenceCoordinator.saveAndAutoExport(workspace: workspace, modelContext: modelContext)
    }
}
