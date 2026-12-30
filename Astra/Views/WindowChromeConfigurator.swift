import AppKit
import SwiftUI

struct WindowChromeCommandBarState: Equatable {
    let isSearchActive: Bool
    let isSidebarHidden: Bool
    let sidebarWidth: CGFloat
    let titleBarHeight: CGFloat?
    let showsNewWorkspaceCommand: Bool
}

enum WindowChromeCommandBarRefreshPolicy {
    static func shouldRefresh(
        previous: WindowChromeCommandBarState?,
        next: WindowChromeCommandBarState,
        previousCommandBarWidth: CGFloat? = nil,
        nextCommandBarWidth: CGFloat? = nil
    ) -> Bool {
        previous != next || widthsDiffer(previousCommandBarWidth, nextCommandBarWidth)
    }

    private static func widthsDiffer(_ previous: CGFloat?, _ next: CGFloat?) -> Bool {
        switch (previous, next) {
        case let (previous?, next?):
            return abs(previous - next) >= 0.5
        case (nil, nil):
            return false
        default:
            return true
        }
    }
}

/// Small AppKit bridge for window chrome that SwiftUI does not fully expose on macOS 14.
///
/// Besides the transparent/unified titlebar tweaks, this installs a leading
/// *titlebar accessory* hosting `AstraLeadingCommandBar`. AppKit pins that
/// accessory right after the traffic lights in every layout, which SwiftUI
/// toolbar placement can't do inside a `NavigationSplitView` (where `.navigation`
/// items slide to the detail column's leading edge when the sidebar is open).
///
/// With workspace navigation the window has no toolbar and no accessory: the
/// row at the top of the content and the band above the bar take their place.
struct WindowChromeConfigurator: NSViewRepresentable {
    @Binding var isSearchActive: Bool
    let sidebarCommands: SidebarTitlebarCommandBridge
    @Binding var isSidebarToggleHovered: Bool
    var isSidebarHidden: Bool
    var sidebarWidth: CGFloat
    var showsNewWorkspaceCommand: Bool
    /// Stored here so that a change of the setting updates this view.
    var usesWorkspaceShell = false

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        configureSoon(from: view, context: context)
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        configureSoon(from: nsView, context: context)
    }

    /// Builds the command bar for a measured title bar height. The height can only
    /// be read once the window exists, so it flows in from the coordinator rather
    /// than being baked in here; the bar uses it to size itself to the title bar
    /// and center its icons on the traffic-light row.
    private func makeCommandBar(
        titleBarHeight: CGFloat?,
        commandBarWidth: CGFloat?
    ) -> AstraLeadingCommandBar {
        AstraLeadingCommandBar(
            isSearchActive: $isSearchActive,
            sidebarCommands: sidebarCommands,
            isSidebarToggleHovered: $isSidebarToggleHovered,
            isSidebarHidden: isSidebarHidden,
            showsNewWorkspaceCommand: showsNewWorkspaceCommand,
            titleBarHeight: titleBarHeight,
            commandBarWidth: commandBarWidth
        )
    }

    private func configureSoon(from view: NSView, context: Context) {
        let makeBar = makeCommandBar
        let isSearchActive = isSearchActive
        let isSidebarHidden = isSidebarHidden
        let sidebarWidth = sidebarWidth
        let showsNewWorkspaceCommand = showsNewWorkspaceCommand
        let coordinator = context.coordinator
        coordinator.usesWorkspaceShell = usesWorkspaceShell
        // Capture view/coordinator weakly: if the representable is torn down (or
        // the window closes) before these blocks run, bail out instead of keeping
        // them alive or re-installing the accessory after teardown.
        DispatchQueue.main.async { [weak view, weak coordinator] in
            guard let view, let coordinator, let window = view.window else { return }
            Self.configure(window, usesWorkspaceShell: coordinator.usesWorkspaceShell)
            coordinator.installLeadingCommands(
                in: window,
                makeBar: makeBar,
                isSearchActive: isSearchActive,
                isSidebarHidden: isSidebarHidden,
                sidebarWidth: sidebarWidth,
                showsNewWorkspaceCommand: showsNewWorkspaceCommand
            )

            // SwiftUI can attach the toolbar after the representable first appears.
            // Reuse the coordinator's current builder (pass none) so this delayed
            // retry can't overwrite a newer one captured by a later update.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak view, weak coordinator] in
                guard let view, let coordinator, let window = view.window else { return }
                Self.configure(window, usesWorkspaceShell: coordinator.usesWorkspaceShell)
                coordinator.installLeadingCommands(in: window)
            }
        }
    }

    private static func configure(_ window: NSWindow, usesWorkspaceShell: Bool) {
        window.titlebarSeparatorStyle = .none
        window.toolbar?.showsBaselineSeparator = false
        // Suppress the "ASTRA" title text above the content without
        // hiding the title region itself — `titleVisibility = .hidden`
        // also collapsed the toolbar layout, pushing `.primaryAction`
        // items off the trailing edge. Setting title to empty keeps the
        // layout intact while removing the visible breadcrumb.
        window.title = ""

        // Extend content behind toolbar (Finder/Mail pattern); astraHiddenToolbarBackground() covers full-screen.
        window.styleMask.insert(.fullSizeContentView)
        window.titlebarAppearsTransparent = true
        // Fixed canvas, not the wallpaper-tinted default, so the strip behind the toolbar matches the detail column.
        window.backgroundColor = Stanford.canvasNSColor

        // Collapse title bar + toolbar into a single row so there's no empty strip above the toolbar items.
        window.toolbarStyle = .unified
        paintSidebarGlassBase(
            in: window,
            color: usesWorkspaceShell ? Stanford.workspaceBarBackgroundNSColor : Stanford.sidebarNSColor
        )
        let hadWorkspaceShell = WorkspaceShellTitlebarCut.setInstalled(usesWorkspaceShell, in: window)
        // Later systems remove the title with `.toolbar(removing: .title)`, and
        // SwiftUI overwrites this value there.
        if #unavailable(macOS 15.0) {
            if usesWorkspaceShell {
                window.titleVisibility = .hidden
            } else if hadWorkspaceShell {
                window.titleVisibility = .visible
            }
        }
    }

    /// macOS 26 wraps the sidebar column in a glass view, which shows through
    /// where the sidebar's SwiftUI background does not reach (behind the window
    /// controls), leaving a darker block at the top of the panel. Give the
    /// glass an opaque base in the sidebar color so the panel is one color.
    private static func paintSidebarGlassBase(in window: NSWindow, color: NSColor) {
        guard #available(macOS 26.0, *), let root = window.contentView else { return }
        var pending: [NSView] = [root]
        while let view = pending.popLast() {
            if let glass = view as? NSGlassEffectView,
               String(describing: type(of: view.superview ?? view)).contains("SplitViewItem") {
                if let holder = glass.contentView {
                    if let base = holder.subviews.lazy.compactMap({ $0 as? SidebarGlassBaseView }).first {
                        base.color = color
                        continue
                    }
                    let base = SidebarGlassBaseView(frame: holder.bounds)
                    base.color = color
                    base.autoresizingMask = [.width, .height]
                    holder.addSubview(base, positioned: .below, relativeTo: nil)
                }
                continue
            }
            pending.append(contentsOf: view.subviews)
        }
    }

    /// Owns the leading titlebar accessory and keeps its hosted command bar sized
    /// to the title bar, so the icons stay centered on the traffic lights as the
    /// title bar height changes (e.g. entering/exiting full screen). Reinstalls on
    /// a new window if the view is reparented (window tabbing/untabbing).
    @MainActor
    final class Coordinator {
        /// The newest value, also for the delayed retry of an earlier update.
        var usesWorkspaceShell = false
        private var hostingView: FullScreenSafeHostingView<AstraLeadingCommandBar>?
        private var accessory: NSTitlebarAccessoryViewController?
        private weak var hostedWindow: NSWindow?
        private var makeBar: ((CGFloat?, CGFloat?) -> AstraLeadingCommandBar)?
        private var lastCommandBarState: WindowChromeCommandBarState?
        private var lastCommandBarWidth: CGFloat?
        private var observers: [NSObjectProtocol] = []

        func installLeadingCommands(
            in window: NSWindow,
            makeBar: ((CGFloat?, CGFloat?) -> AstraLeadingCommandBar)? = nil,
            isSearchActive: Bool? = nil,
            isSidebarHidden: Bool? = nil,
            sidebarWidth: CGFloat? = nil,
            showsNewWorkspaceCommand: Bool? = nil
        ) {
            // Adopt a builder only when a fresh one is supplied. The delayed retry
            // (and the full-screen observer) pass nil and reuse the stored builder,
            // so a block scheduled by an earlier SwiftUI update can't clobber a
            // newer builder — and its stale binding values — over it.
            if let makeBar { self.makeBar = makeBar }
            guard !usesWorkspaceShell else {
                if hostingView != nil { teardown() }
                return
            }
            guard let builder = self.makeBar else { return }
            guard let state = commandBarState(
                for: window,
                isSearchActive: isSearchActive,
                isSidebarHidden: isSidebarHidden,
                sidebarWidth: sidebarWidth,
                showsNewWorkspaceCommand: showsNewWorkspaceCommand
            ) else { return }

            // Already installed in this same window → refresh only when visible
            // command state changes. Hover-only state changes must not replace the
            // hosted SwiftUI root mid-click.
            if hostingView != nil, hostedWindow === window {
                refreshBarIfNeeded(state: state)
                return
            }

            // The view was reparented into a different NSWindow (e.g. window
            // tabbing / "Move Tab to New Window") or the old window went away.
            // Detach the stale accessory + observers before reinstalling, so the
            // new window gets the controls and no orphan is left behind.
            if hostingView != nil {
                teardown()
            }

            self.hostedWindow = window
            // FullScreenSafe: a plain NSHostingView here crashes the app when
            // SwiftUI invalidates constraints during the enter-full-screen
            // display cycle (see FullScreenSafeHostingView).
            let host = FullScreenSafeHostingView(rootView: builder(state.titleBarHeight, nil))
            host.frame = NSRect(origin: .zero, size: host.fittingSize)

            let controller = NSTitlebarAccessoryViewController()
            controller.layoutAttribute = .leading
            controller.view = host
            window.addTitlebarAccessoryViewController(controller)
            hostingView = host
            accessory = controller

            observeTitleBarChanges(of: window)
            refreshBar(state: state)
        }

        /// Removes the accessory + title-bar observers from the currently hosted
        /// window so the controls can be reinstalled on a new one (window
        /// tabbing/untabbing). No-op for the accessory if its window is already
        /// gone — AppKit drops the accessory when the window deallocates.
        private func teardown() {
            if let accessory, let window = hostedWindow,
               let index = window.titlebarAccessoryViewControllers.firstIndex(of: accessory) {
                window.removeTitlebarAccessoryViewController(at: index)
            }
            accessory = nil
            hostingView = nil
            let center = NotificationCenter.default
            observers.forEach(center.removeObserver)
            observers.removeAll()
        }

        /// Rebuilds the bar at the current measured title bar height and resizes
        /// the host to match, so its content centers on the traffic-light row.
        /// Runs on every SwiftUI update and whenever the title bar resizes.
        private func refreshBarIfNeeded(state: WindowChromeCommandBarState) {
            guard WindowChromeCommandBarRefreshPolicy.shouldRefresh(
                previous: lastCommandBarState,
                next: state,
                previousCommandBarWidth: lastCommandBarWidth,
                nextCommandBarWidth: commandBarWidth(for: state)
            ) else {
                return
            }
            refreshBar(state: state)
        }

        private func refreshBarForTitleBarChange() {
            guard let window = hostedWindow, let lastCommandBarState else { return }
            guard let state = commandBarState(
                for: window,
                isSearchActive: lastCommandBarState.isSearchActive,
                isSidebarHidden: lastCommandBarState.isSidebarHidden,
                sidebarWidth: lastCommandBarState.sidebarWidth,
                showsNewWorkspaceCommand: lastCommandBarState.showsNewWorkspaceCommand
            ) else { return }
            refreshBarIfNeeded(state: state)
        }

        private func refreshBar(state: WindowChromeCommandBarState) {
            guard let host = hostingView, let makeBar else { return }
            let commandBarWidth = commandBarWidth(for: state)
            host.rootView = makeBar(state.titleBarHeight, commandBarWidth)
            // Force the layout pass before reading fittingSize, so the size
            // reflects the just-assigned root view rather than a cached one.
            host.performSafeLayoutSubtreeIfNeeded()
            // Sub-point size changes aren't visible but do trigger a full
            // toolbar relayout, which can ping-pong with the measurement above.
            let fitting = host.fittingSize
            if abs(host.frame.width - fitting.width) >= 0.5 || abs(host.frame.height - fitting.height) >= 0.5 {
                host.frame.size = fitting
            }
            lastCommandBarState = state
            lastCommandBarWidth = commandBarWidth
        }

        private func commandBarState(
            for window: NSWindow,
            isSearchActive: Bool?,
            isSidebarHidden: Bool?,
            sidebarWidth: CGFloat?,
            showsNewWorkspaceCommand: Bool?
        ) -> WindowChromeCommandBarState? {
            let searchActive = isSearchActive ?? lastCommandBarState?.isSearchActive
            let sidebarHidden = isSidebarHidden ?? lastCommandBarState?.isSidebarHidden
            let resolvedSidebarWidth = sidebarWidth ?? lastCommandBarState?.sidebarWidth
            let resolvedShowsNewWorkspaceCommand = showsNewWorkspaceCommand ?? lastCommandBarState?.showsNewWorkspaceCommand
            guard let searchActive, let sidebarHidden, let resolvedSidebarWidth, let resolvedShowsNewWorkspaceCommand else { return nil }
            return WindowChromeCommandBarState(
                isSearchActive: searchActive,
                isSidebarHidden: sidebarHidden,
                sidebarWidth: resolvedSidebarWidth,
                titleBarHeight: titleBarHeight(of: window),
                showsNewWorkspaceCommand: resolvedShowsNewWorkspaceCommand
            )
        }

        private func commandBarWidth(for state: WindowChromeCommandBarState) -> CGFloat? {
            guard let host = hostingView, host.window != nil else { return nil }
            let accessoryLeadingX = host.convert(.zero, to: nil).x
            return AstraLeadingCommandBarLayout.commandBarWidth(
                sidebarWidth: state.sidebarWidth,
                accessoryLeadingX: accessoryLeadingX,
                isSidebarHidden: state.isSidebarHidden
            )
        }

        /// Height of the title bar band the traffic lights are vertically centered
        /// in: the window's total height minus its laid-out content area. `nil`
        /// until the window is measurable (`> 0`), so the bar falls back to its
        /// intrinsic height and re-centers once the measurement is available.
        /// Rounded to whole points: mid-layout sub-point flutter would otherwise
        /// count as a state change and rebuild the bar every cycle, visibly
        /// shifting the rest of the toolbar back and forth.
        private func titleBarHeight(of window: NSWindow) -> CGFloat? {
            let height = (window.frame.height - window.contentLayoutRect.height).rounded()
            return height > 0 ? height : nil
        }

        /// The title bar height only changes when the window enters or leaves full
        /// screen (plain resizes don't move it); re-center the bar when it does.
        private func observeTitleBarChanges(of window: NSWindow) {
            let center = NotificationCenter.default
            let names: [NSNotification.Name] = [
                NSWindow.didEnterFullScreenNotification,
                NSWindow.didExitFullScreenNotification
            ]
            for name in names {
                let token = center.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                    // Hop onto the main actor explicitly instead of asserting the
                    // delivery context, so this can't trap if the notification is
                    // ever delivered off the main-actor executor.
                    Task { @MainActor in self?.refreshBarForTitleBarChange() }
                }
                observers.append(token)
            }
        }

        deinit {
            let center = NotificationCenter.default
            observers.forEach(center.removeObserver)
            // Detach the accessory too, so a recreated representable can't leave a
            // duplicate or orphaned accessory on the window. Hop to the main actor
            // for the AppKit call, capturing the values rather than the
            // deallocating `self`.
            guard let accessory, let window = hostedWindow else { return }
            Task { @MainActor in
                if let index = window.titlebarAccessoryViewControllers.firstIndex(of: accessory) {
                    window.removeTitlebarAccessoryViewController(at: index)
                }
            }
        }
    }
}

extension View {
    func astraWindowChrome(
        isSearchActive: Binding<Bool>,
        sidebarCommands: SidebarTitlebarCommandBridge,
        isSidebarToggleHovered: Binding<Bool>,
        isSidebarHidden: Bool,
        sidebarWidth: CGFloat,
        showsNewWorkspaceCommand: Bool,
        usesWorkspaceShell: Bool = false
    ) -> some View {
        background {
            WindowChromeConfigurator(
                isSearchActive: isSearchActive,
                sidebarCommands: sidebarCommands,
                isSidebarToggleHovered: isSidebarToggleHovered,
                isSidebarHidden: isSidebarHidden,
                sidebarWidth: sidebarWidth,
                showsNewWorkspaceCommand: showsNewWorkspaceCommand,
                usesWorkspaceShell: usesWorkspaceShell
            )
            .frame(width: 0, height: 0)
        }
    }

    // Extracted: inlining this on ContentView's body chain exceeded the type-checker inference budget.
    func astraHiddenToolbarBackground() -> some View {
        toolbarBackground(.hidden, for: .windowToolbar)
    }
}

/// Opaque base under the sidebar's glass. A layer color is resolved once, so
/// this re-resolves the dynamic sidebar color whenever the appearance changes.
private final class SidebarGlassBaseView: NSView {
    var color: NSColor = Stanford.sidebarNSColor {
        didSet { if color !== oldValue { needsDisplay = true } }
    }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = color.cgColor
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
