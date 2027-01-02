import AppKit
import SwiftUI

/// Small AppKit bridge for window chrome that SwiftUI does not fully expose on macOS 14.
///
/// The window has no toolbar: the row at the top of the content and the band
/// above the workspace bar take its place.
struct WindowChromeConfigurator: NSViewRepresentable {
    /// Never the same twice, so each update of the window gets here: AppKit can
    /// rebuild the title bar, and the sidebar's glass, at any time.
    private let updatedAt = ContinuousClock.now

    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        configureSoon(from: view)
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        configureSoon(from: nsView)
    }

    private func configureSoon(from view: NSView) {
        // Weakly: the window can close before these blocks run.
        DispatchQueue.main.async { [weak view] in
            guard let window = view?.window else { return }
            Self.configure(window)

            // SwiftUI can change the title bar after the representable first appears.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak view] in
                guard let window = view?.window else { return }
                Self.configure(window)
            }
        }
    }

    private static func configure(_ window: NSWindow) {
        window.titlebarSeparatorStyle = .none
        window.toolbar?.showsBaselineSeparator = false
        window.title = ""

        // Extend content behind toolbar (Finder/Mail pattern); astraHiddenToolbarBackground() covers full-screen.
        window.styleMask.insert(.fullSizeContentView)
        window.titlebarAppearsTransparent = true
        // Fixed canvas, not the wallpaper-tinted default, so the strip behind the toolbar matches the detail column.
        window.backgroundColor = Stanford.canvasNSColor

        // Collapse title bar + toolbar into a single row so there's no empty strip above the toolbar items.
        window.toolbarStyle = .unified
        paintSidebarGlassBase(in: window)
        WorkspaceShellTitlebarCut.install(in: window)
        // Later systems remove the title with `.toolbar(removing: .title)`, and
        // SwiftUI overwrites this value there.
        if #unavailable(macOS 15.0) { window.titleVisibility = .hidden }
    }

    /// macOS 26 wraps the sidebar column in a glass view, which shows through
    /// where the sidebar's SwiftUI background does not reach (behind the window
    /// controls), leaving a darker block at the top of the panel. Give the
    /// glass an opaque base in the sidebar color so the panel is one color.
    private static func paintSidebarGlassBase(in window: NSWindow) {
        guard #available(macOS 26.0, *), let root = window.contentView else { return }
        var pending: [NSView] = [root]
        while let view = pending.popLast() {
            if let glass = view as? NSGlassEffectView,
               String(describing: type(of: view.superview ?? view)).contains("SplitViewItem") {
                if let holder = glass.contentView {
                    if holder.subviews.contains(where: { $0 is SidebarGlassBaseView }) { continue }
                    let base = SidebarGlassBaseView(frame: holder.bounds)
                    base.autoresizingMask = [.width, .height]
                    holder.addSubview(base, positioned: .below, relativeTo: nil)
                }
                continue
            }
            pending.append(contentsOf: view.subviews)
        }
    }
}

extension View {
    func astraWindowChrome() -> some View {
        background { WindowChromeConfigurator().frame(width: 0, height: 0) }
    }

    // Extracted: inlining this on ContentView's body chain exceeded the type-checker inference budget.
    func astraHiddenToolbarBackground() -> some View {
        toolbarBackground(.hidden, for: .windowToolbar)
    }
}

/// Opaque base under the sidebar's glass. A layer color is resolved once, so
/// this re-resolves the dynamic color of the bar whenever the appearance changes.
private final class SidebarGlassBaseView: NSView {
    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = Stanford.workspaceBarBackgroundNSColor.cgColor
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
