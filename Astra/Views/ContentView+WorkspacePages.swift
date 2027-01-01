import AppKit
import SwiftUI
import SwiftData
import ASTRAModels

/// The pages of the browser in a window with workspace navigation.
///
/// `WorkspacePageStore` owns the pages, `RightPanelPresentationModel` their
/// tabs, and `TaskPages` says which task has one. Today's
/// `ShelfBrowserSessionStore` makes a browser for each task that opens, so
/// nothing here asks it for one.
extension ContentView {
    /// The task that is open, as the owner of a page.
    var openTaskOwner: ShelfBrowserOwner? {
        guard let task = selectedTask, task.isLive else { return nil }
        return ShelfBrowserOwner(task)
    }

    /// What the detail area knows of the pages, and what it does when one closes
    /// by itself.
    var workspacePagesScope: WorkspacePagesScope {
        WorkspacePagesScope(
            pages: workspacePageContext,
            didCloseByItself: workspacePages.didCloseByItself,
            showNextTab: { followSelectedShelfTab(takesFocus: false) },
            isAskedFor: workspacePages.isAskedFor,
            showWorkspace: showWorkspace
        )
    }

    /// The shelf of another workspace is not on screen.
    private func showWorkspace(of owner: ShelfFilesOwner) {
        guard shelfOwner != owner, let workspace = workspacesInBarOrder.first(where: {
            ShelfFilesOwner(id: $0.id, ownerID: $0.persistentModelID) == owner
        }) else { return }
        openWorkspaceSection(.overview, in: workspace)
    }

    /// For the composer. Nil where a task cannot get a page.
    private var workspacePageContext: WorkspacePageContext? {
        guard let shelfOwner, canPresentWorkspaceCanvasItem(.browser),
              !startsNothing(in: shownWorkspace) else { return nil }
        return WorkspacePageContext(store: workspacePages, owner: shelfOwner, shownPage: shownPage, show: showPage)
    }

    /// The page of the selected tab. `WorkspaceShownPageScope` knows whether
    /// there is room for the shelf.
    private var shownPage: ShelfBrowserSession? {
        let shelf = rightPanel.shelf(of: shelfOwner)
        return shelf.isOpen ? shelf.selected?.pageID.flatMap(workspacePages.page) : nil
    }

    // MARK: - Opening

    /// "Browser" of a shelf that has no page yet.
    func emptyShelfPage() -> UUID? {
        shelfOwner.map { workspacePages.emptyPage(in: $0).bridgeSessionID }
    }

    /// A tile of "New tab".
    func openShelfOffer(_ item: WorkspaceCanvasItem) {
        let tab = WorkspaceShelfTab(canvasItem: item) ?? emptyShelfPage().map(WorkspaceShelfTab.page)
        if let tab { openShelfTab(tab) }
    }

    func openShelfAddress(_ address: String) {
        guard canPresentWorkspaceCanvasItem(.browser),
              let url = ShelfBrowserAddress.normalizedURL(from: address) else { return }
        openShelfPage(showing: url, source: "new_tab")
    }

    /// The page that shows this already, or a page of its own.
    func openShelfPage(showing url: URL, source: String) {
        guard let shelfOwner else { return }
        let page = workspacePages.page(showing: url, in: shelfOwner, source: source)
        openShelfTab(.page(page.bridgeSessionID))
    }

    /// The buttons of today's toolbar for one of the two engines.
    func openShelfBrowser(engine: ShelfBrowserEngine) {
        presentCanvas(.browser)
        if let page = shownPage, page.engine != engine { page.engine = engine }
    }

    /// From the chip in the composer.
    private func showPage(_ page: ShelfBrowserSession) {
        guard workspacePages.workspace(of: page.bridgeSessionID) == shelfOwner else {
            return WorkspacePageStore.showInItsWindow(page.bridgeSessionID)
        }
        openShelfTab(.page(page.bridgeSessionID))
    }

    // MARK: - Tasks

    /// Both callers saved the task before and launch it only after this. While
    /// the task cannot take the page, it waits for the next one.
    func giveDraftPage(to task: AgentTask) {
        guard TaskPageOwnership.takesPageOfComposer(task), let workspace = task.workspace, workspace.isLive else { return }
        workspacePages.giveDraft(
            of: ShelfFilesOwner(id: workspace.id, ownerID: workspace.persistentModelID), to: ShelfBrowserOwner(task)
        )
    }

    /// What the workspace and the open task allow in the browser.
    func applyToPages(_ policy: BrowserSessionPolicy) {
        guard let shelfOwner else { return }
        workspacePages.apply(
            .init(adapters: policy.enabledBrowserAdapters, isGitHubReadOnly: policy.githubReadOnlyMode),
            in: shelfOwner, openTask: openTaskOwner
        )
    }

    // MARK: - The navigation of the window

    /// Each navigation has browsers of its own, and a task must not see one of
    /// the navigation that is not there.
    func connectWorkspacePages() {
        workspacePages.tabs = rightPanel
        if usesWorkspaceShell { browserSessionStore.hideFromLaunches() } else { workspacePages.makeAllPrivate() }
    }
}
