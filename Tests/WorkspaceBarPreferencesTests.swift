import Foundation
import Testing
import ASTRAModels
@testable import ASTRA

@Suite("Workspace bar preferences")
@MainActor
struct WorkspaceBarPreferencesTests {
    private func workspace(_ name: String, starred: Bool = false) -> Workspace {
        let workspace = Workspace(name: name, primaryPath: "")
        workspace.isStarred = starred
        return workspace
    }

    @Test("Other workspaces starts closed and remembers that it was opened")
    func othersOpenPersists() {
        let defaults = InMemoryDefaults()
        let preferences = WorkspaceBarPreferences(defaults: defaults)
        #expect(!preferences.isOthersOpen)
        preferences.setOthersOpen(true)
        #expect(WorkspaceBarPreferences(defaults: defaults).isOthersOpen)
        preferences.setOthersOpen(false)
        #expect(!WorkspaceBarPreferences(defaults: defaults).isOthersOpen)
    }

    @Test("Archived starts closed and remembers that it was opened")
    func archivedOpenPersists() {
        let defaults = InMemoryDefaults()
        let preferences = WorkspaceBarPreferences(defaults: defaults)
        #expect(!preferences.isArchivedOpen)
        preferences.setArchivedOpen(true)
        #expect(WorkspaceBarPreferences(defaults: defaults).isArchivedOpen)
        #expect(!WorkspaceBarPreferences(defaults: defaults).isOthersOpen)
    }

    /// Two owners would each keep the order they read, and the next workspace
    /// opened in one window would write over what the other stored.
    @Test("The bars of two windows have one owner of the order")
    func windowsShareTheOwner() {
        func bar() -> WorkspaceBarContainerView {
            WorkspaceBarContainerView(
                appUpdateController: AppUpdateController(), activityModel: WorkspaceBarActivityModel(),
                workspaces: [], selectedWorkspace: nil, onOpenWorkspace: { _ in }, onSearch: {},
                onNewWorkspace: {}, onImportWorkspace: {}, onNewTask: { _ in }
            )
        }
        #expect(bar().preferences === bar().preferences)
    }

    @Test("The order is the one that was stored")
    func readsStoredOrder() {
        let alpha = workspace("Alpha"), beta = workspace("Beta"), starred = workspace("Zulu", starred: true)
        let all = [alpha, beta, starred]
        let defaults = InMemoryDefaults([
            AppStorageKeys.workspaceSidebarSortMode: WorkspaceSidebarSortMode.manual.rawValue
        ])
        WorkspaceSidebarOrderingStore.save(
            WorkspaceSidebarOrderingState(manualOrderIDs: [beta.id, alpha.id]), defaults: defaults)
        #expect(WorkspaceBarPreferences(defaults: defaults).ordered(all).map(\.name) == ["Zulu", "Beta", "Alpha"])
    }

    @Test("An unknown stored order falls back to the name")
    func unknownSortMode() {
        let defaults = InMemoryDefaults([AppStorageKeys.workspaceSidebarSortMode: "someday"])
        #expect(WorkspaceBarPreferences(defaults: defaults).sortMode == .name)
    }

    @Test("Recently used puts the workspace that was opened last first, inside its group")
    func recentOrder() {
        let alpha = workspace("Alpha"), beta = workspace("Beta"), starred = workspace("Zulu", starred: true)
        let all = [alpha, beta, starred]
        let defaults = InMemoryDefaults()
        let preferences = WorkspaceBarPreferences(defaults: defaults)
        preferences.setSortMode(.recent, workspaces: all)
        preferences.recordUse(of: alpha.id, workspaces: all, at: Date(timeIntervalSince1970: 1))
        preferences.recordUse(of: beta.id, workspaces: all, at: Date(timeIntervalSince1970: 2))
        #expect(preferences.ordered(all).map(\.name) == ["Zulu", "Beta", "Alpha"])
        #expect(WorkspaceBarPreferences(defaults: defaults).ordered(all).map(\.name) == ["Zulu", "Beta", "Alpha"])
    }

    @Test("A use recorded before the workspaces are read keeps the manual order")
    func emptyListDoesNotForget() {
        let alpha = workspace("Alpha"), beta = workspace("Beta")
        let defaults = InMemoryDefaults()
        WorkspaceSidebarOrderingStore.save(
            WorkspaceSidebarOrderingState(manualOrderIDs: [beta.id, alpha.id]), defaults: defaults)
        let preferences = WorkspaceBarPreferences(defaults: defaults)
        preferences.recordUse(of: alpha.id, workspaces: [])
        #expect(WorkspaceSidebarOrderingStore.load(defaults: defaults).manualOrderIDs == [beta.id, alpha.id])
        // A workspace that is gone leaves the list once the others are known.
        preferences.recordUse(of: alpha.id, workspaces: [alpha])
        #expect(WorkspaceSidebarOrderingStore.load(defaults: defaults).manualOrderIDs == [alpha.id])
    }

    @Test("A drag moves a workspace only in the manual order, and never across the star groups")
    func move() {
        let alpha = workspace("Alpha"), beta = workspace("Beta"), starred = workspace("Zulu", starred: true)
        let all = [alpha, beta, starred]
        let preferences = WorkspaceBarPreferences(defaults: InMemoryDefaults())
        #expect(!preferences.move(alpha.id, onto: beta.id, workspaces: all))
        preferences.setSortMode(.manual, workspaces: all)
        #expect(preferences.move(alpha.id, onto: beta.id, workspaces: all))
        #expect(preferences.ordered(all).map(\.name) == ["Zulu", "Beta", "Alpha"])
        #expect(!preferences.move(alpha.id, onto: starred.id, workspaces: all))
    }
}
