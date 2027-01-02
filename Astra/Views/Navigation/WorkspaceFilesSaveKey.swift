import AppKit
import SwiftUI

/// Whether ⌘S belongs to the Files page. The shelf beside it can show another
/// document with a Save button, and SwiftUI gives the key to the button that
/// appeared last, also while the person types in the other text.
enum WorkspaceFilesSaveKeyRule {
    /// `focus` is the frame of the view that has the keyboard, nil when only
    /// the window has it. In the page the key is always the page's, so that it
    /// never saves the other text by surprise. Without a focus it is the
    /// page's when there is something to save.
    static func isForPage(focus: CGRect?, page: CGRect, hasUnsavedText: Bool) -> Bool {
        guard let focus, !focus.isNull else { return hasUnsavedText }
        return page.contains(CGPoint(x: focus.midX, y: focus.midY))
    }
}

/// Put it behind the page, with its size.
struct WorkspaceFilesSaveKey: NSViewRepresentable {
    let hasUnsavedText: () -> Bool
    let onSave: () -> Void

    func makeNSView(context: Context) -> WorkspaceFilesSaveKeyView { WorkspaceFilesSaveKeyView() }

    func updateNSView(_ nsView: WorkspaceFilesSaveKeyView, context: Context) {
        nsView.isCovered = context.environment.isCoveredByShelf
        nsView.hasUnsavedText = hasUnsavedText
        nsView.onSave = onSave
    }

    static func dismantleNSView(_ nsView: WorkspaceFilesSaveKeyView, coordinator: ()) { nsView.stop() }
}

@MainActor
final class WorkspaceFilesSaveKeyView: NSView {
    /// The page keeps its place under a shelf that has the whole window. Text in
    /// the shelf then lies inside the page's frame, and the key is the shelf's.
    var isCovered = false
    var hasUnsavedText: () -> Bool = { false }
    var onSave: (() -> Void)?
    private var monitor: Any?

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        stop()
        guard window != nil else { return }
        // Before the window looks for a button with this shortcut.
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            self?.takes(event) == true ? nil : event
        }
    }

    func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }

    func takes(_ event: NSEvent) -> Bool {
        guard !isCovered, let window, event.window === window, window.attachedSheet == nil,
              event.charactersIgnoringModifiers?.lowercased() == "s",
              event.modifierFlags.intersection([.command, .option, .control, .shift]) == .command else { return false }
        let focused = window.firstResponder as? NSView
        guard WorkspaceFilesSaveKeyRule.isForPage(
            focus: focused.map { $0.convert($0.visibleRect, to: nil) },
            page: convert(bounds, to: nil),
            hasUnsavedText: hasUnsavedText()
        ) else { return false }
        if let text = focused as? NSTextView, text.hasMarkedText() {
            // Keeps what an input method composes. Ending a composition does
            // not tell the owner of the text, so this does.
            text.unmarkText()
            text.inputContext?.discardMarkedText()
            text.didChangeText()
        }
        onSave?()
        return true
    }
}
