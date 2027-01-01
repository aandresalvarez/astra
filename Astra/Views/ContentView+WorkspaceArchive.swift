import SwiftUI
import ASTRAModels

/// Archive, Restore and "Delete forever" in a window. `WorkspaceArchiveModel`
/// asks and tells; what the window does for each answer is here.
extension ContentView {
    var workspaceArchiveActions: WorkspaceArchiveActions {
        WorkspaceArchiveActions(
            work: { coordinator.archiveWork(in: $0) },
            contents: { WorkspaceArchiveContents(of: $0, in: modelContext) },
            unsavedWork: { workspace in
                let session = markdownSessionStore.openSession(
                    forWorkspaceID: workspace.id, ownerID: workspace.persistentModelID
                )
                return .documents(in: session.map { [$0] } ?? [])
            },
            archive: { followingCounts(coordinator.archiveWorkspace($0)) },
            restore: { followingCounts(coordinator.restoreWorkspace($0)) },
            delete: { followingCounts(deleteWorkspaceIfSaved($0)) },
            place: archivePlace,
            leave: leaveArchivedWorkspace,
            open: openRestoredWorkspace
        )
    }

    /// True for an archived workspace: no task, routine or app starts in it.
    func startsNothing(in workspace: Workspace?) -> Bool {
        WorkspaceArchiveScope.isArchived(workspace)
    }

    /// The order of the bar, starred first.
    var workspacesInBarOrder: [Workspace] {
        WorkspaceBarPreferences().ordered(workspaces)
    }

    /// For the line in place of the composer of a task.
    var restoreWorkspaceKeepingTask: (AgentTask) -> Void {
        { task in
            if let workspace = task.workspace { workspaceArchive.restore(workspace, keeping: task) }
        }
    }

    /// The counts of the bar follow at once instead of waiting for the store to
    /// notice.
    private func followingCounts(_ isSaved: Bool) -> Bool {
        if isSaved {
            workspaceActivity.taskStore.refreshNow(context: modelContext)
            refreshRunningTaskCount()
        }
        return isSaved
    }

    /// Where the window is, when that is in this workspace.
    private func archivePlace(in workspace: Workspace) -> WorkspaceArchivePlace? {
        guard openGlobalPage == nil, shownWorkspace?.id == workspace.id else { return nil }
        return selectedTask.map(WorkspaceArchivePlace.task) ?? .section(sceneSelection.workspaceSection)
    }

    /// Goes to the first workspace in use when this one is open. A page over all
    /// workspaces stays, and without another workspace in use this one does: its
    /// band has the way back.
    private func leaveArchivedWorkspace(_ workspace: Workspace) {
        if shownWorkspace?.id == workspace.id {
            let next = WorkspaceBarList.firstInUse(ordered: workspacesInBarOrder)
            if let next, openGlobalPage != nil {
                sceneSelection.replaceWorkspaceBehindGlobalPage(with: next)
            } else if let next {
                openWorkspaceSection(.overview, in: next)
            } else if sceneSelection.isComposingWorkspaceApp {
                openWorkspaceSection(.apps, in: workspace)
            }
        }
        closeBrowserPages(of: workspace)
    }

    /// A page that is open in the background keeps running, so it closes with
    /// its workspace. The documents stay open: nothing runs in them, and one can
    /// hold text that is not saved.
    private func closeBrowserPages(of workspace: Workspace) {
        let owner = ShelfFilesOwner(id: workspace.id, ownerID: workspace.persistentModelID)
        rightPanel.dropShelfTabs(.browser, in: owner)
        WorkspacePageStore.closeAll(of: owner)
    }

    private func openRestoredWorkspace(_ workspace: Workspace, at place: WorkspaceArchivePlace) {
        // The task that is open stays as it is, with its scroll position.
        if case .task(let task) = place, selectedTask === task, task.isLive, task.workspace?.id == workspace.id { return }
        switch place {
        case .task(let task) where task.isLive && task.workspace?.id == workspace.id:
            openExistingTask(task)
        case .task:
            openWorkspaceSection(.tasks, in: workspace)
        case .section(let section):
            openWorkspaceSection(section, in: workspace)
        }
    }
}
