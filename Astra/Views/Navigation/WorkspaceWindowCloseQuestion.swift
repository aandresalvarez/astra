import AppKit
import SwiftUI

/// Asks before the window closes with unsaved documents. The text of a Context
/// page is not in the question: it is still there when a window opens again.
struct WorkspaceWindowCloseQuestion: NSViewRepresentable {
    let documents: ShelfMarkdownSessionStore

    func makeNSView(context: Context) -> WorkspaceWindowCloseView { WorkspaceWindowCloseView() }

    func updateNSView(_ nsView: WorkspaceWindowCloseView, context: Context) {
        nsView.mayClose = { [weak documents] in
            guard let documents else { return true }
            return WorkspaceUnsavedWork.documents(in: documents.openSessions).mayGoOn(onDiscard: {
                // A window that is gone can keep its documents for a while, and
                // quitting would ask about this text again.
                documents.openSessions.forEach { $0.discardUnsavedText() }
            })
        }
        nsView.follow()
    }

    static func dismantleNSView(_ nsView: WorkspaceWindowCloseView, coordinator: ()) { nsView.stop() }
}

@MainActor
final class WorkspaceWindowCloseView: NSView {
    var mayClose: () -> Bool {
        get { gate.mayClose }
        set { gate.mayClose = newValue }
    }

    private let gate = WorkspaceWindowCloseGate()
    private weak var followed: NSWindow?

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        follow()
    }

    /// SwiftUI owns the delegate of its windows, so this stands before it and
    /// passes everything else on.
    func follow() {
        if followed !== window { stop() }
        guard let window, window.delegate !== gate else { return }
        gate.next = window.delegate
        window.delegate = gate
        followed = window
    }

    func stop() {
        if let followed, followed.delegate === gate { followed.delegate = gate.next }
        followed = nil
        gate.next = nil
    }
}

@MainActor
final class WorkspaceWindowCloseGate: NSObject, NSWindowDelegate {
    weak var next: (any NSWindowDelegate)?
    var mayClose: () -> Bool = { true }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard next?.windowShouldClose?(sender) ?? true else { return false }
        return mayClose()
    }

    override func responds(to selector: Selector!) -> Bool {
        super.responds(to: selector) || next?.responds(to: selector) == true
    }

    override func forwardingTarget(for selector: Selector!) -> Any? {
        next?.responds(to: selector) == true ? next : super.forwardingTarget(for: selector)
    }
}
