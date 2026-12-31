import SwiftUI

/// The single owner of right-panel presentation.
///
/// Before this model, `isWorkspaceRightRailVisible` was a plain `ContentView`
/// persisted flag written directly from four independent call sites
/// (`startWorkspaceAppStudio`, `toggleAppPreviewCanvas`, `handleSidebarToggle`,
/// `restoreRememberedWorkspaceCanvasItemIfAvailable`) in addition to the three
/// call sites that already funneled through helpers — the same "uncoordinated
/// writers" shape `SidebarPresentationModel` was built to kill for the sidebar.
/// This model consolidates all of them: the durable "rail wanted" intent
/// (`isRailShown`, persisted) and the transient active canvas item
/// (`activeCanvasItem`) both live here, and every presentation mutation funnels
/// through one of the methods below. Task-owned remembered canvas state is
/// handled separately by `WorkspaceCanvasItemPreferenceService`. `ContentView` only reads
/// the two published properties (via read-only forwarding computed
/// properties) and calls these methods — it never writes either property
/// directly.
///
/// The rendered `WorkspaceRightPanel` mode (`.canvas` takes priority over
/// `.context`, the workspace inspector rail) is still derived where it is
/// consumed, in `ContentDetailAreaView.activeRightPanel` — that view only
/// receives plain bindings, not this model, so its derivation reads the same
/// two properties this model owns.
///
/// With workspace navigation the right side is two panels that can be open
/// together: Details, which is the rail's intent, and one shelf with tabs for
/// each workspace. `shelves` then owns what the shelf shows, and
/// `activeCanvasItem(in:)` follows from its selected tab. The stored
/// `activeCanvasItem` belongs to today's navigation and stays nil.
@MainActor
final class RightPanelPresentationModel: ObservableObject {
    /// Durable "the user wants the workspace context rail visible" intent.
    /// Persisted directly via `UserDefaults` — mirrors
    /// `SidebarPresentationModel.isSidebarShown` — defaulting to visible.
    @Published private(set) var isRailShown: Bool

    /// The transient active shelf item (plan / markdown / browser / query /
    /// app preview). It is never persisted by this presentation owner.
    @Published private(set) var activeCanvasItem: WorkspaceCanvasItem?

    private let defaults: UserDefaults
    private static let railShownDefaultsKey = "isWorkspaceRightRailVisible"
    /// Details of the open task, apart from the rail of today's navigation:
    /// who has that rail open has not asked for this column.
    private static let taskDetailsShownDefaultsKey = "astra.taskDetails.isShown.v1"

    /// True from a launch that opens no right panel until it has landed on the
    /// new-task composer. While it is, the shelf item a restored task remembers
    /// is not reopened; reopening a task afterwards restores it as always.
    private var isLaunching: Bool

    /// `opensClosed` is for app launch: the rail starts closed and the saved
    /// preference is left exactly as the user last set it, so every persistence
    /// rule applies again once the user is working.
    init(defaults: UserDefaults = .standard, opensClosed: Bool = false) {
        self.defaults = defaults
        self.isRailShown = opensClosed ? false : ((defaults.object(forKey: Self.railShownDefaultsKey) as? Bool) ?? true)
        self.isLaunching = opensClosed
    }

    /// Marks the launch landing as done, so a remembered shelf item can restore.
    func finishLaunchLanding() {
        isLaunching = false
    }

    // MARK: - Derived presentation

    /// Whether any right-side panel is presented — the signal
    /// `SidebarPresentationModel` needs to decide whether it can dock
    /// alongside this panel or must present as an overlay drawer.
    func hasAnyPanelPresented(
        hasWorkspace: Bool, hasOpenTask: Bool = true, shelfOwner: ShelfFilesOwner? = nil
    ) -> Bool {
        // An open shelf can show "New tab", which is no canvas item.
        let isShelfOpen = usesShelfTabs ? shelf(of: shelfOwner).isOpen : activeCanvasItem != nil
        return isShelfOpen || (hasWorkspace && isRailPresented(hasOpenTask: hasOpenTask))
    }

    /// With workspace navigation the rail is the details of the open task, so a
    /// window without one shows none. `isRailShown` keeps what the person chose.
    func isRailPresented(hasOpenTask: Bool) -> Bool {
        isRailShown && (!usesShelfTabs || hasOpenTask)
    }

    /// The shelf item on screen. `owner` is the workspace of the window, and
    /// only the shelf with tabs asks for it.
    func activeCanvasItem(in owner: ShelfFilesOwner?) -> WorkspaceCanvasItem? {
        usesShelfTabs ? shelf(of: owner).canvasItem : activeCanvasItem
    }

    // MARK: - Rail intent

    /// Show the workspace context rail, clearing any transient canvas item. As
    /// the details of a task it is a column beside the shelf, which stays.
    func presentRail() {
        if usesShelfTabs { lastOpenedPanel = .details } else { setActiveCanvasItem(nil) }
        isRailShown = true
        persistRailShown()
    }

    /// Hide the rail without touching the active canvas item.
    func dismissRail() {
        isRailShown = false
        persistRailShown()
    }

    /// Binding-style setter mirroring the former `setRightRailPresented`: show
    /// routes through `presentRail`, hide just clears the rail flag.
    func setRailPresented(_ isPresented: Bool) {
        if isPresented {
            presentRail()
        } else {
            dismissRail()
        }
    }

    // MARK: - Canvas item intent

    /// Present a transient shelf item, dismissing the rail. With a shelf of tabs
    /// the item opens as a tab, and the rail stays. `newPage` makes the page that
    /// the browser shows in a shelf without one.
    func presentCanvas(
        _ item: WorkspaceCanvasItem, in owner: ShelfFilesOwner? = nil, newPage: () -> UUID? = { nil }
    ) {
        guard !usesShelfTabs else {
            if let owner { openShelfItem(item, in: owner, newPage: newPage) }
            return
        }
        hideRailWithoutClearingCanvasItem()
        setActiveCanvasItem(item)
    }

    /// The single place transient `activeCanvasItem` is written.
    func setActiveCanvasItem(_ item: WorkspaceCanvasItem?) {
        activeCanvasItem = item
    }

    /// Hide the rail without touching the active canvas item or the
    /// remembered per-conversation item — used by callers that are about to
    /// set `activeCanvasItem` themselves (App Studio start/toggle), where the
    /// rail-dismiss and canvas-item-set are two separate, sequential steps
    /// rather than the atomic swap `presentCanvas` performs. Mirrors the
    /// former direct writes in `startWorkspaceAppStudio` and
    /// `toggleAppPreviewCanvas`. Beside a shelf with tabs the rail stays.
    func hideRailWithoutClearingCanvasItem() {
        guard !usesShelfTabs else { return }
        isRailShown = false
        persistRailShown()
    }

    /// If the task-owned remembered item can be shown and nothing is currently
    /// presented, restore it without writing durable state. Not while launching,
    /// and not with a shelf of tabs: opening a task does not change that shelf.
    func restoreRememberedItemIfAvailable(
        rememberedItem: WorkspaceCanvasItem?,
        canPresent: (WorkspaceCanvasItem) -> Bool,
        willRestore: (WorkspaceCanvasItem) -> Void = { _ in }
    ) -> WorkspaceCanvasItem? {
        guard !isLaunching, !usesShelfTabs, WorkspaceCanvasItemPreference.shouldRestoreRememberedItem(
            activeItem: activeCanvasItem,
            isRightRailVisible: isRailShown,
            rememberedItem: rememberedItem,
            canPresentRememberedItem: rememberedItem.map(canPresent) ?? false
        ), let item = rememberedItem else {
            return nil
        }

        // Capture transition facts before either observable property changes.
        willRestore(item)
        isRailShown = false
        persistRailShown()
        setActiveCanvasItem(item)
        return item
    }

    private func persistRailShown() {
        defaults.set(isRailShown, forKey: usesShelfTabs ? Self.taskDetailsShownDefaultsKey : Self.railShownDefaultsKey)
    }

    // MARK: - The shelf with tabs of workspace navigation

    /// Whether this window has workspace navigation, and with it one shelf with
    /// tabs for each workspace and Details beside it.
    @Published private(set) var usesShelfTabs = false
    /// In memory only: the tabs of a workspace live as long as the window.
    @Published private(set) var shelves: [ShelfFilesOwner: WorkspaceShelfTabs] = [:]
    /// The shelf covers the header and the page, but not the workspace bar.
    @Published private(set) var isShelfWide = false
    /// Which panel shows in a window without room for both.
    @Published private(set) var lastOpenedPanel: WorkspaceSidePanel = .shelf

    /// Both navigations keep what they show for the time that they are back,
    /// except the shelf item of today's: its task can be another one by then.
    /// Details comes back as the person left it, also after a launch: it shows
    /// only once a task is open, so the window still starts with none.
    func setUsesShelfTabs(_ usesShelfTabs: Bool) {
        guard self.usesShelfTabs != usesShelfTabs else { return }
        self.usesShelfTabs = usesShelfTabs
        isRailShown = usesShelfTabs
            ? defaults.bool(forKey: Self.taskDetailsShownDefaultsKey)
            : (defaults.object(forKey: Self.railShownDefaultsKey) as? Bool) ?? true
        activeCanvasItem = nil
        isShelfWide = false
    }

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
