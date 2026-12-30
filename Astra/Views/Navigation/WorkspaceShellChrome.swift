import AppKit
import SwiftUI

/// Measures of the one-row window: the header row is drawn by SwiftUI at the
/// top of the detail column, and the window has no toolbar.
enum WorkspaceShellLayout {
    /// Height of the band with the traffic lights when a window has no toolbar.
    static let titleBandHeight: CGFloat = 32
    /// Where the band is free after the traffic lights. In full screen there
    /// are none.
    static func titleBandLeadingInset(isFullScreen: Bool) -> CGFloat { isFullScreen ? 14 : 86 }

    /// Whether a window has room for a bar with names. Beside a right panel the
    /// limit is the one of today's sidebar, less the width that the bar saves.
    /// A window that is not measured yet counts as wide.
    static func fitsBarNames(windowWidth: CGFloat, hasRightSidePanel: Bool) -> Bool {
        guard windowWidth > 0 else { return true }
        let bar = SidebarColumnWidths.wideBar.minimum
        guard hasRightSidePanel else { return windowWidth >= bar + PanelLayoutGeometry.detailMinWidth }
        let saved = SidebarColumnWidths.taskSidebar.minimum - bar
        return windowWidth >= PanelLayoutGeometry.compactPanelMutualExclusionWidth - saved
    }
}

/// What a double click on a title bar does, from System Settings.
enum WorkspaceShellTitlebarDoubleClick: Equatable {
    case zoom, minimize, nothing

    init(setting: String?) {
        switch setting {
        case "Minimize": self = .minimize
        case "None": self = .nothing
        default: self = .zoom
        }
    }
}

/// The free part of a row at the top of the window: it moves the window, and a
/// double click zooms it. Place it over the row's color and under its buttons;
/// under an opaque SwiftUI color it gets no clicks.
struct WorkspaceShellDragArea: NSViewRepresentable {
    func makeNSView(context: Context) -> WorkspaceShellDragNSView { WorkspaceShellDragNSView() }
    func updateNSView(_ nsView: WorkspaceShellDragNSView, context: Context) {}
}

@MainActor
final class WorkspaceShellDragNSView: NSView {
    // AppKit would start the drag before `mouseDown` and lose the double click.
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        guard let window, !window.styleMask.contains(.fullScreen) else { return }
        guard event.clickCount == 2 else {
            window.performDrag(with: event)
            return
        }
        switch WorkspaceShellTitlebarDoubleClick(
            setting: UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick")
        ) {
        case .zoom: window.performZoom(nil)
        case .minimize: window.performMiniaturize(nil)
        case .nothing: break
        }
    }
}

/// Without a toolbar, AppKit tells the window server that the whole title bar
/// band moves the window, also where a SwiftUI button lies under it. This view
/// takes the band out of that region; `WorkspaceShellDragArea` moves the window
/// instead. It lets every click through.
@MainActor
final class WorkspaceShellTitlebarCut: NSView {
    override var mouseDownCanMoveWindow: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    /// Safe to call on every update: AppKit can rebuild the title bar. Returns
    /// whether it was installed before.
    @discardableResult
    static func setInstalled(_ installed: Bool, in window: NSWindow) -> Bool {
        guard let bar = window.standardWindowButton(.closeButton)?.superview else { return false }
        let existing = bar.subviews.filter { $0 is WorkspaceShellTitlebarCut }
        guard installed == existing.isEmpty else { return !existing.isEmpty }
        guard installed else {
            existing.forEach { $0.removeFromSuperview() }
            return true
        }
        let cut = WorkspaceShellTitlebarCut(frame: bar.bounds)
        cut.autoresizingMask = [.width, .height]
        bar.addSubview(cut, positioned: .below, relativeTo: nil)
        return false
    }
}

/// Tells SwiftUI whether its window is in full screen, where the traffic lights
/// are hidden and the band above the bar needs no room for them.
struct WorkspaceShellFullScreenReader: NSViewRepresentable {
    @Binding var isFullScreen: Bool

    func makeNSView(context: Context) -> ReaderView { ReaderView() }
    func updateNSView(_ nsView: ReaderView, context: Context) {
        nsView.onChange = { if isFullScreen != $0 { isFullScreen = $0 } }
    }

    @MainActor
    final class ReaderView: NSView {
        var onChange: ((Bool) -> Void)?

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            super.viewWillMove(toWindow: newWindow)
            NotificationCenter.default.removeObserver(self)
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            let center = NotificationCenter.default
            center.addObserver(self, selector: #selector(entered), name: NSWindow.willEnterFullScreenNotification, object: window)
            center.addObserver(self, selector: #selector(left), name: NSWindow.willExitFullScreenNotification, object: window)
            let now = window.styleMask.contains(.fullScreen)
            // Not in this pass: it can be part of a SwiftUI update.
            DispatchQueue.main.async { [weak self] in self?.onChange?(now) }
        }

        @objc private func entered() { onChange?(true) }
        @objc private func left() { onChange?(false) }
    }
}

/// Takes the window's title out of its title bar, where the row would have it
/// under its buttons. The window keeps it for its menu. Before macOS 15 the
/// window chrome hides it instead.
struct WorkspaceShellTitleRemoval: ViewModifier {
    let isOn: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(macOS 15.0, *) {
            content.toolbar(removing: isOn ? .title : nil)
        } else {
            content
        }
    }
}

/// The open task's own controls (files, diagnostics, more). They keep their
/// state in the task view and are drawn in the row above it, as its toolbar
/// items were.
struct WorkspaceShellTaskControls {
    let view: AnyView

    struct Key: PreferenceKey {
        static var defaultValue: WorkspaceShellTaskControls? { nil }
        static func reduce(value: inout WorkspaceShellTaskControls?, nextValue: () -> WorkspaceShellTaskControls?) {
            value = value ?? nextValue()
        }
    }
}
