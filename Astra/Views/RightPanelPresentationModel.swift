import SwiftUI

/// The single owner of the panels on the right side of the window.
///
/// Two of them can be open together: the details of the open task, and one
/// shelf with tabs for each workspace. `ContentView` reads the published values
/// and calls the methods below; nothing else writes them.
@MainActor
final class RightPanelPresentationModel: ObservableObject {
    /// Whether the person wants the details of the open task. It is kept for the
    /// next launch, and a window without an open task shows none.
    @Published private(set) var isDetailsShown: Bool
    /// In memory only: the tabs of a workspace live as long as the window.
    @Published private(set) var shelves: [ShelfFilesOwner: WorkspaceShelfTabs] = [:]
    /// The shelf covers the header and the page, but not the workspace bar.
    @Published private(set) var isShelfWide = false
    /// Which panel shows in a window without room for both.
    @Published private(set) var lastOpenedPanel: WorkspaceSidePanel = .shelf

    private let defaults: UserDefaults
    private static let detailsShownDefaultsKey = "astra.taskDetails.isShown.v1"

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        isDetailsShown = defaults.bool(forKey: Self.detailsShownDefaultsKey)
    }

    // MARK: - Derived presentation

    /// Whether a panel takes room from the page: the signal
    /// `SidebarPresentationModel` needs to decide whether the workspace bar
    /// still has room for its names.
    func hasAnyPanelPresented(hasWorkspace: Bool, hasOpenTask: Bool, shelfOwner: ShelfFilesOwner?) -> Bool {
        // An open shelf can show "New tab", which is no canvas item.
        shelf(of: shelfOwner).isOpen || (hasWorkspace && showsDetails(hasOpenTask: hasOpenTask))
    }

    func showsDetails(hasOpenTask: Bool) -> Bool {
        isDetailsShown && hasOpenTask
    }

    // MARK: - The details of the open task

    func setDetailsShown(_ isShown: Bool) {
        if isShown { lastOpenedPanel = .details }
        isDetailsShown = isShown
        defaults.set(isShown, forKey: Self.detailsShownDefaultsKey)
    }

    // MARK: - The shelf

    func shelf(of owner: ShelfFilesOwner?) -> WorkspaceShelfTabs {
        owner.flatMap { shelves[$0] } ?? WorkspaceShelfTabs()
    }

    func showShelf(of owner: ShelfFilesOwner) {
        updateShelf(of: owner) { $0.show() }
        lastOpenedPanel = .shelf
    }

    func hideShelf(of owner: ShelfFilesOwner) {
        updateShelf(of: owner) { $0.hide() }
    }

    func openShelfTab(_ tab: WorkspaceShelfTab, in owner: ShelfFilesOwner) {
        updateShelf(of: owner) { $0.open(tab) }
        lastOpenedPanel = .shelf
    }

    /// The browser is the page that the person saw last.
    func openShelfItem(_ item: WorkspaceCanvasItem, in owner: ShelfFilesOwner, newPage: () -> UUID?) {
        let tab = WorkspaceShelfTab(canvasItem: item)
            ?? (shelf(of: owner).lastPage ?? newPage()).map(WorkspaceShelfTab.page)
        if let tab { openShelfTab(tab, in: owner) }
    }

    func openShelfDocument(_ id: String, isLoaded: Bool, in owner: ShelfFilesOwner) {
        updateShelf(of: owner) { $0.openDocument(id, isLoaded: isLoaded) }
        lastOpenedPanel = .shelf
    }

    func selectShelfTab(_ tab: WorkspaceShelfTab, in owner: ShelfFilesOwner) {
        updateShelf(of: owner) { $0.select(tab) }
    }

    func closeShelfTabs(_ tabs: [WorkspaceShelfTab], in owner: ShelfFilesOwner) {
        updateShelf(of: owner) { $0.close(tabs) }
    }

    /// Something other than the person took this kind of tab away. The rest of
    /// the shelf stays.
    func dropShelfTabs(_ item: WorkspaceCanvasItem, in owner: ShelfFilesOwner) {
        updateShelf(of: owner) { $0.drop(item) }
    }

    /// App Studio ends for the whole window, whatever workspace is open by then.
    func dropAppPreviewTabs() {
        for owner in Array(shelves.keys) { dropShelfTabs(.appPreview, in: owner) }
    }

    func reconcileShelfDocuments(_ documents: [String], in owner: ShelfFilesOwner) {
        updateShelf(of: owner) { $0.reconcile(documents: documents) }
    }

    func setShelfWide(_ isWide: Bool) {
        // It stays when the window gets too narrow for both panels.
        if isWide { lastOpenedPanel = .shelf }
        if isShelfWide != isWide { isShelfWide = isWide }
    }

    /// The workspace is gone.
    func forgetShelf(of owner: ShelfFilesOwner) {
        if shelf(of: owner).isOpen { setShelfWide(false) }
        shelves.removeValue(forKey: owner)
    }

    private func updateShelf(of owner: ShelfFilesOwner, _ change: (inout WorkspaceShelfTabs) -> Void) {
        let before = shelf(of: owner)
        var after = before
        change(&after)
        guard after != before else { return }
        shelves[owner] = after
        if before.isOpen, !after.isOpen { setShelfWide(false) }
    }
}

/// What a page does by itself: no other tab moves, and a hidden shelf stays
/// hidden. And what another window asks for.
extension RightPanelPresentationModel: WorkspacePageTabs {
    func showShelfPage(_ id: UUID, in owner: ShelfFilesOwner) {
        openShelfTab(.page(id), in: owner)
    }

    func openShelfPage(_ id: UUID, from opener: UUID, in owner: ShelfFilesOwner) {
        updateShelf(of: owner) { $0.openPage(id, from: opener) }
    }

    func closeShelfPage(_ id: UUID, in owner: ShelfFilesOwner) {
        closeShelfTabs([.page(id)], in: owner)
    }
}
