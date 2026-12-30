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
    func hasAnyPanelPresented(hasWorkspace: Bool, hasOpenTask: Bool = true) -> Bool {
        activeCanvasItem != nil || (hasWorkspace && isRailPresented(hasOpenTask: hasOpenTask))
    }

    /// With workspace navigation the rail is the details of the open task, so a
    /// window without one shows none, and none beside a shelf that was open
    /// before the task. `isRailShown` keeps what the person chose.
    @Published private(set) var needsOpenTask = false

    func setNeedsOpenTask(_ needsOpenTask: Bool) {
        if self.needsOpenTask != needsOpenTask { self.needsOpenTask = needsOpenTask }
    }

    func isRailPresented(hasOpenTask: Bool) -> Bool {
        isRailShown && (!needsOpenTask || (hasOpenTask && activeCanvasItem == nil))
    }

    // MARK: - Rail intent

    /// Show the workspace context rail, clearing any transient canvas item.
    func presentRail() {
        setActiveCanvasItem(nil)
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

    /// Present a transient shelf item, dismissing the rail.
    func presentCanvas(_ item: WorkspaceCanvasItem, hasOpenTask: Bool = true) {
        hideRailWithoutClearingCanvasItem(hasOpenTask: hasOpenTask)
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
    /// `toggleAppPreviewCanvas`.
    ///
    /// With workspace navigation and no open task there is no rail to hide. What
    /// the person chose for it then stays, for the next task and for a window
    /// that goes back to today's navigation.
    func hideRailWithoutClearingCanvasItem(hasOpenTask: Bool = true) {
        guard hasOpenTask || !needsOpenTask else { return }
        isRailShown = false
        persistRailShown()
    }

    /// If the task-owned remembered item can be shown and nothing is currently
    /// presented, restore it without writing durable state. Not while launching.
    func restoreRememberedItemIfAvailable(
        rememberedItem: WorkspaceCanvasItem?,
        canPresent: (WorkspaceCanvasItem) -> Bool,
        willRestore: (WorkspaceCanvasItem) -> Void = { _ in }
    ) -> WorkspaceCanvasItem? {
        guard !isLaunching, WorkspaceCanvasItemPreference.shouldRestoreRememberedItem(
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
        defaults.set(isRailShown, forKey: Self.railShownDefaultsKey)
    }
}
