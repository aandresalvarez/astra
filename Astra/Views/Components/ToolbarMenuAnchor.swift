import SwiftUI
import AppKit

/// Anchors an AppKit menu to a SwiftUI control.
struct ToolbarMenuAnchorView: NSViewRepresentable {
    @Binding var anchor: NSView?

    func makeNSView(context: Context) -> NSView {
        let view = ToolbarMenuAnchorNSView()
        resolve(view)
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        resolve(nsView)
    }

    private func resolve(_ nsView: NSView) {
        guard anchor == nil || anchor !== nsView else { return }
        DispatchQueue.main.async {
            if anchor == nil || anchor !== nsView {
                anchor = nsView
            }
        }
    }
}

final class ToolbarMenuAnchorNSView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }
}

final class ToolbarClosureMenuItem: NSMenuItem {
    private let handler: () -> Void

    init(title: String, systemSymbolName: String, handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(performMenuAction), keyEquivalent: "")
        target = self
        image = NSImage(systemSymbolName: systemSymbolName, accessibilityDescription: nil)
    }

    @available(*, unavailable)
    required init(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    @objc private func performMenuAction() {
        handler()
    }
}
