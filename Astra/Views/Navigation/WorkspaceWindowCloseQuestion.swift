import AppKit
import SwiftData
import SwiftUI

/// Asks before the window closes with pages that tasks use, and with text that
/// is not saved.
struct WorkspaceWindowCloseQuestion: NSViewRepresentable {
    let documents: ShelfMarkdownSessionStore
    let pages: WorkspacePageStore
    let routines: RoutinePagesState
    let capabilities: CapabilityPagesState

    func makeNSView(context: Context) -> WorkspaceWindowCloseView { WorkspaceWindowCloseView() }

    func updateNSView(_ nsView: WorkspaceWindowCloseView, context: Context) {
        let modelContext = context.environment.modelContext
        nsView.mayClose = { [weak nsView, weak documents, weak pages, weak routines, weak capabilities] in
            // The window that closes, which can be behind another one.
            let window = nsView?.window
            guard Self.mayClosePages(pages?.pagesInUse ?? 0, ask: { Self.ask($0, over: window) }) else { return false }
            let text = WorkspaceWindowText(
                documents: documents?.openSessions ?? [], routines: routines.map { [$0] } ?? [],
                capabilities: capabilities.map { [$0] } ?? []
            )
            guard WorkspaceUnsavedWork.allowsClosing(window, with: text, modelContext: modelContext) else {
                return false
            }
            pages?.closeAll()
            return true
        }
        nsView.windowChanged = { [weak pages] in pages?.window = $0 }
        nsView.follow()
    }

    /// Return keeps the window open.
    static func mayClosePages(_ inUse: Int, ask: @MainActor (Int) -> Bool) -> Bool {
        inUse == 0 || ask(inUse)
    }

    private static func ask(_ inUse: Int, over window: NSWindow?) -> Bool {
        var closes = false
        AppAlert(TaskPageWords.closingWindowTitle(inUse), TaskPageWords.closingWindowDetail(inUse)) {
            AppAlertButton(TaskPageWords.keepOpen, isDefault: true)
            AppAlertButton(TaskPageWords.closeWindow) { closes = true }
        }.runModal(over: window)
        return closes
    }

    static func dismantleNSView(_ nsView: WorkspaceWindowCloseView, coordinator: ()) { nsView.stop() }
}

@MainActor
final class WorkspaceWindowCloseView: NSView {
    var mayClose: () -> Bool {
        get { gate.mayClose }
        set { gate.mayClose = newValue }
    }

    var windowChanged: ((NSWindow) -> Void)? {
        didSet { if let window { windowChanged?(window) } }
    }

    private let gate = WorkspaceWindowCloseGate()
    private weak var followed: NSWindow?

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        follow()
        if let window { windowChanged?(window) }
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
