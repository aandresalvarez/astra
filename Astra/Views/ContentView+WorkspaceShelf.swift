import AppKit
import SwiftUI
import SwiftData
import ASTRAModels

/// The shelf with tabs and the details of the open task, in a window with
/// workspace navigation.
///
/// `RightPanelPresentationModel` owns the tabs, and the session of the workspace
/// owns the documents. What is here moves both together.
extension ContentView {
    /// Whose shelf the window shows. Nil on a page over all workspaces and in a
    /// window with nothing open: there is no shelf there, and no button for one.
    var shelfOwner: ShelfFilesOwner? {
        guard usesWorkspaceShell, openGlobalPage == nil else { return nil }
        guard let workspace = effectiveWorkspace else { return selectedTask == nil ? nil : .unscoped }
        return workspace.isLive ? ShelfFilesOwner(id: workspace.id, ownerID: workspace.persistentModelID) : nil
    }

    /// The open documents of the workspace. No task is bound to them: that
    /// would change the selected document with each task.
    var workspaceDocuments: ShelfMarkdownSession {
        markdownSessionStore.session(
            for: nil, workspaceID: effectiveWorkspaceID, pinnedToTask: false,
            taskOwnerID: nil, workspaceOwnerID: effectiveWorkspace?.persistentModelID
        )
    }

    private var currentShelf: WorkspaceShelfTabs { rightPanel.shelf(of: shelfOwner) }

    var sidePanelRequest: WorkspaceSidePanelRequest {
        let shelf = currentShelf
        return WorkspaceSidePanelRequest(
            wantsDetails: effectiveWorkspace != nil && isWorkspaceRightRailVisible,
            wantsShelf: shelf.isOpen,
            lastOpened: rightPanel.lastOpenedPanel,
            hasBrowserTab: shelf.hasBrowser,
            hasPreviewTab: shelf.tabs.contains(.appPreview)
        )
    }

    // MARK: - The panels

    @ViewBuilder
    var taskDetails: some View {
        if let task = selectedTask, task.isLive, let workspace = effectiveWorkspace, workspace.isLive {
            TaskDetailsColumn(
                task: task,
                workspace: workspace,
                sshReloadTrigger: sshReloadTrigger,
                model: taskDetailsModel,
                actions: TaskDetailsActions(
                    openOutput: openGeneratedFile,
                    openChangedFile: openWorkspaceFileInShelf,
                    openRoutine: beginEditingSchedule,
                    showTaskCreated: handleTaskCreated,
                    repeatTask: repeatOpenTask,
                    editServer: beginEditingSSHConnection
                )
            )
        }
    }

    @ViewBuilder
    func workspaceShelf(isBesideContextPage: Bool) -> some View {
        if let shelfOwner {
            let shelf = rightPanel.shelf(of: shelfOwner)
            WorkspaceShelfView(
                shelf: shelf,
                isWide: rightPanel.isShelfWide,
                isTaskOpen: selectedTask != nil,
                documents: workspaceDocuments,
                browser: currentBrowserSession,
                actions: shelfActions,
                page: shelfPage
            )
            .background {
                // Both have a Save button with ⌘S then.
                if isBesideContextPage, let documentID = shelf.selected?.documentID, let workspace = effectiveWorkspace {
                    WorkspaceShellSaveKey(
                        workspace: workspace, contextDrafts: .shared, shelf: workspaceDocuments,
                        documentID: documentID, coversPage: rightPanel.isShelfWide
                    )
                }
            }
            .id(shelfOwner)
        }
    }

    private var shelfActions: WorkspaceShelfActions {
        WorkspaceShelfActions(
            select: selectShelfTab,
            close: { tab in closeShelfTabs { $0 == tab } },
            closeOthers: { tab in closeShelfTabs { $0 != tab } },
            newTab: { openShelfTab(.start) },
            showInBrowser: { tab in if let id = tab.documentID { openGeneratedFile(id) } },
            save: { id in
                workspaceDocuments.saveDocument(id)
                return workspaceDocuments.document(withID: id)?.isDirty != true
            },
            toggleWide: toggleShelfWide,
            hide: { setShelfItem(nil, intent: .explicitUserChoice) }
        )
    }

    @ViewBuilder
    private func shelfPage(_ tab: WorkspaceShelfTab) -> some View {
        let hasTask = selectedTask?.isLive == true
        switch tab {
        case .start:
            WorkspaceShelfStartPage(
                workspace: effectiveWorkspace,
                task: selectedTask,
                offers: shelfOffers,
                takesFocus: { shelfFocus.take() },
                actions: WorkspaceShelfStartActions(
                    open: openShelfTab,
                    openFile: openFileOfWorkspace,
                    openOutput: openGeneratedFile,
                    openAddress: openShelfAddress
                )
            )
        case .files:
            if let workspace = effectiveWorkspace, workspace.isLive {
                WorkspaceFilesTab(
                    workspace: workspace,
                    task: selectedTask,
                    session: workspaceDocuments,
                    files: workspaceFiles,
                    serversReloadTrigger: sshReloadTrigger,
                    onAddServer: { showingSSHEditor = true },
                    onOpenGeneratedFile: openGeneratedFile,
                    onOpen: openFileOfWorkspace
                )
            }
        case .document(let id):
            WorkspaceDocumentTab(session: workspaceDocuments, documentID: id, workspace: effectiveWorkspace)
        case .browser:
            ShelfBrowserPanelView(
                session: currentBrowserSession,
                isPresented: shelfTabBinding(.browser),
                isPinnedToTask: browserPinnedToTaskBinding
            )
        case .plan:
            if let notice = WorkspaceShelfNotice.text(for: tab, hasTask: hasTask, hasContent: hasWorkspaceCanvasContent) {
                WorkspaceShelfNotice(text: notice)
            } else {
                WorkspaceCanvasPanelView(selectedTask: selectedTask, isPresented: shelfTabBinding(.plan))
            }
        case .query:
            // A query that is on screen stays there: the person can be writing in it.
            let isShown = hasTask && shelfQuery.taskID == selectedTask?.persistentModelID
            if let notice = WorkspaceShelfNotice.text(
                for: tab, hasTask: hasTask, hasContent: isShown || selectedTaskHasQueryShelfContent
            ) {
                WorkspaceShelfNotice(text: notice)
            } else if isShown {
                ShelfQueryPanelView(
                    session: querySession,
                    workspace: effectiveWorkspace,
                    task: selectedTask,
                    utilityRuntime: queryUtilityRuntime,
                    isPresented: shelfTabBinding(.query)
                )
            } else {
                // Never the query of the task before, not even for a moment.
                Color.clear
            }
        case .appPreview:
            ShelfWorkspaceAppPreviewView(session: workspaceAppStudioSession, workspace: effectiveWorkspace)
        }
    }

    /// The buttons inside a panel that close it close its tab.
    private func shelfTabBinding(_ tab: WorkspaceShelfTab) -> Binding<Bool> {
        Binding(
            get: { currentShelf.selected == tab },
            set: { isPresented in if !isPresented { closeShelfTabs { $0 == tab } } }
        )
    }

    /// Plan and Query only while the open task has one.
    private var shelfOffers: WorkspaceShelfStartOffers {
        var tabs: [WorkspaceShelfTab] = []
        if effectiveWorkspace != nil, canPresentWorkspaceCanvasItem(.markdown) { tabs.append(.files) }
        if canPresentWorkspaceCanvasItem(.browser) { tabs.append(.browser) }
        if selectedTask != nil {
            if canPresentWorkspaceCanvasItem(.plan) { tabs.append(.plan) }
            if canPresentWorkspaceCanvasItem(.query) { tabs.append(.query) }
        }
        // A closed preview has no other way back while App Studio is open.
        if canPresentWorkspaceCanvasItem(.appPreview) { tabs.append(.appPreview) }
        return WorkspaceShelfStartOffers(tabs: tabs)
    }

    // MARK: - What the person does

    func setTaskDetailsPresented(_ isPresented: Bool) {
        commitWorkspaceCanvasItemChange {
            if isPresented { rightPanel.presentRail() } else { rightPanel.setRailPresented(false) }
        }
    }

    func showShelf() {
        guard let shelfOwner else { return }
        commitWorkspaceCanvasItemChange { rightPanel.showShelf(of: shelfOwner) }
        followSelectedShelfTab()
    }

    private func toggleShelfWide() {
        let isWide = !rightPanel.isShelfWide
        // The composer under the shelf would get what the person types.
        if isWide { NSApp.keyWindow?.makeFirstResponder(nil) }
        commitWorkspaceCanvasItemChange { rightPanel.setShelfWide(isWide) }
    }

    /// The person goes to another page or task, so that has to be visible.
    func showPageBesideShelf() { rightPanel.setShelfWide(false) }

    private func openShelfTab(_ tab: WorkspaceShelfTab) {
        guard let shelfOwner else { return }
        if tab == .browser {
            currentBrowserSession.bindToTask(selectedTask?.id, ownerID: selectedTask?.persistentModelID)
            loadPreferredGeneratedHTMLForBrowserShelfIfNeeded(source: "browser_shelf_open")
        }
        commitWorkspaceCanvasItemChange { rightPanel.openShelfTab(tab, in: shelfOwner) }
        followSelectedShelfTab()
    }

    private func selectShelfTab(_ tab: WorkspaceShelfTab) {
        guard let shelfOwner else { return }
        commitWorkspaceCanvasItemChange { rightPanel.selectShelfTab(tab, in: shelfOwner) }
        followSelectedShelfTab()
    }

    /// The question about text that is not saved comes before this.
    private func closeShelfTabs(where isClosing: (WorkspaceShelfTab) -> Bool) {
        guard let shelfOwner else { return }
        let shelf = rightPanel.shelf(of: shelfOwner)
        let closing = shelf.tabs.filter(isClosing)
        guard !closing.isEmpty else { return }
        let session = workspaceDocuments
        // A file that is still being read would come back as a tab.
        if closing.contains(where: { $0.documentID.map(shelf.pendingDocuments.contains) == true }) {
            session.cancelPendingDocumentLoad()
        }
        commitWorkspaceCanvasItemChange {
            closing.compactMap(\.documentID).forEach(session.closeDocument)
            rightPanel.closeShelfTabs(closing, in: shelfOwner)
        }
        followSelectedShelfTab()
    }

    // MARK: - Files and pages

    /// A click in the tree, or a hit of the field in "New tab".
    private func openFileOfWorkspace(_ url: URL) {
        let target = WorkspaceShelfFileRule.target(
            for: url.path,
            browserAddress: currentBrowserSession.currentURL,
            canUseBrowser: canPresentWorkspaceCanvasItem(.browser)
        )
        if target == .browser { openGeneratedFile(url.path) } else { openDocumentTab(url) }
    }

    /// Reads the file, also when it is open: it can have changed. A document
    /// with text that is not saved stays as it is.
    func openDocumentTab(_ url: URL) {
        guard let owner = shelfOwner else { return }
        let session = workspaceDocuments
        guard session.document(withID: url.path) == nil, !session.documents.isEmpty else {
            return showDocumentTab(url, in: session, of: owner)
        }
        // The file can be open with another path, when its folder has two. Two
        // documents of one file would write over each other.
        Task {
            let openID = await session.openDocumentID(of: url)
            guard shelfOwner == owner else { return }
            showDocumentTab(openID.map { URL(fileURLWithPath: $0) } ?? url, in: session, of: owner)
        }
    }

    private func showDocumentTab(_ url: URL, in session: ShelfMarkdownSession, of owner: ShelfFilesOwner) {
        let isLoaded = session.document(withID: url.path) != nil
        commitWorkspaceCanvasItemChange {
            rightPanel.openShelfDocument(url.path, isLoaded: isLoaded, in: owner)
        }
        if isLoaded { session.selectDocument(url.path) }
        readDocument(url, in: session)
    }

    private func readDocument(_ url: URL, in session: ShelfMarkdownSession) {
        let request = session.prepareLoad(url)
        Task { await session.load(request) }
    }

    private func openShelfAddress(_ address: String) {
        guard let shelfOwner, canPresentWorkspaceCanvasItem(.browser) else { return }
        let session = currentBrowserSession
        session.bindToTask(selectedTask?.id, ownerID: selectedTask?.persistentModelID)
        session.load(address, source: "new_tab")
        commitWorkspaceCanvasItemChange { rightPanel.openShelfTab(.browser, in: shelfOwner) }
    }

    // MARK: - What follows

    /// Brings the owner of the content to the tab that is on screen now.
    private func followSelectedShelfTab() {
        let shelf = currentShelf
        guard shelf.isOpen, let tab = shelf.selected else { return }
        if tab == .start { shelfFocus.request() }
        if tab == .query { showQueryOfSelectedTask() }
        guard let id = tab.documentID else { return }
        if shelf.selectedPendingDocument == nil {
            workspaceDocuments.selectDocument(id)
        } else {
            // Another file took its place while it was being read.
            readDocument(URL(fileURLWithPath: id), in: workspaceDocuments)
        }
    }

    /// The Query tab follows the open task. This runs when the tab comes on
    /// screen, and when ASTRA knows the query of the task that was just opened.
    func showQueryOfSelectedTask() {
        guard usesWorkspaceShell, activeWorkspaceCanvasItem == .query,
              let task = selectedTask, selectedTaskHasQueryShelfContent else { return }
        var blankID: String?
        switch shelfQuery.step(
            for: task.persistentModelID, path: selectedTaskPreferredQueryPath,
            documents: querySession.documents, selectedID: querySession.selectedDocumentID
        ) {
        case .stay:
            return
        case .select(let id):
            querySession.selectDocument(id)
        case .openBlank(let id):
            if let id { querySession.selectDocument(id) } else { querySession.newScratchQuery() }
            blankID = querySession.selectedDocumentID
        case .load(let path):
            querySession.loadFile(URL(fileURLWithPath: path))
        }
        shelfQuery.show(task.persistentModelID, blankID: blankID)
    }

    /// One function gives a tab to each document that the session opens, and
    /// takes the tab of each one that it drops.
    func reconcileShelf(of owner: ShelfFilesOwner?, with documents: [ShelfMarkdownDocument]) {
        guard let owner else { return }
        rightPanel.reconcileShelfDocuments(documents.map(\.id), in: owner)
    }

    /// What the writers of today's `activeCanvasItem` mean for a shelf with
    /// tabs. Nil from the person hides the shelf, and its tabs stay. Any other
    /// nil says that this item is over, so only its tab goes.
    func setShelfItem(_ item: WorkspaceCanvasItem?, intent: WorkspaceCanvasPreferenceIntent) {
        guard let shelfOwner else { return }
        commitWorkspaceCanvasItemChange {
            if let item {
                rightPanel.openShelfTab(WorkspaceShelfTab(canvasItem: item), in: shelfOwner)
            } else if intent == .explicitUserChoice {
                rightPanel.hideShelf(of: shelfOwner)
            } else if let current = activeWorkspaceCanvasItem {
                rightPanel.dropShelfTabs(current, in: shelfOwner)
            }
        }
        followSelectedShelfTab()
    }

    /// The workspace turned a kind of shelf off. Plan and Query stay when only
    /// the task changed: they say what is missing.
    func dropDisabledShelfTabs() {
        let policy = shelfAvailabilityPolicy
        let session = workspaceDocuments
        closeShelfTabs { tab in
            guard let item = tab.canvasItem, policy.isOff(item) else { return false }
            // Text that is not saved would go with its tab.
            return tab.documentID.map { session.document(withID: $0)?.isDirty != true } ?? true
        }
    }
}

/// "New tab" has the caret when the person asked for it, and not when it comes
/// back with a workspace. Read once, by the page that appears.
@MainActor
final class WorkspaceShelfFocusRequest {
    private var isPending = false

    func request() { isPending = true }

    func take() -> Bool {
        defer { isPending = false }
        return isPending
    }
}
