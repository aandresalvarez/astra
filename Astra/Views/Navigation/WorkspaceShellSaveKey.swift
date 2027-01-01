import AppKit
import SwiftData
import SwiftUI
import ASTRAModels

/// Whose text ⌘S saves while the Context page and the Files shelf are both on
/// screen. Each has a Save button with that shortcut, and SwiftUI gives the key
/// to the one that appeared last, also while the person types in the other.
enum WorkspaceShellSaveTarget: Equatable {
    case page
    case shelf

    /// The shelf while the keyboard is in it or it covers the page, and when
    /// the page has nothing to save. `focus` is the frame of the view that has
    /// the keyboard, in the same coordinates as `shelf`.
    static func resolve(
        focus: CGRect?, shelf: CGRect, coversPage: Bool, pageHasDraft: Bool
    ) -> WorkspaceShellSaveTarget {
        if coversPage || !pageHasDraft { return .shelf }
        guard let focus, !focus.isNull, shelf.contains(CGPoint(x: focus.midX, y: focus.midY)) else { return .page }
        return .shelf
    }
}

extension WorkspaceContextDraft {
    /// Whether `saveForKey` has something to do. An open fact counts without a
    /// change too: the key closes it.
    var hasWorkForSaveKey: Bool { hasChangedInstructions || fact != nil }
}

extension WorkspaceContextSaver {
    /// ⌘S on the page, as its two Save buttons share it: changed instructions
    /// have the key, and otherwise the open fact has it.
    func saveForKey(_ draft: WorkspaceContextDraft) {
        if draft.hasChangedInstructions {
            saveInstructions(of: draft)
        } else {
            saveFact(of: draft)
        }
    }
}

/// Put it behind the shelf, with the size of the shelf, only while the Context
/// page is beside it.
struct WorkspaceShellSaveKey: View {
    let workspace: Workspace
    let contextDrafts: WorkspaceContextDraftStore
    let shelf: ShelfMarkdownSession
    let documentID: String
    let coversPage: Bool
    @Environment(\.modelContext) private var modelContext

    var body: some View {
        WorkspaceShellSaveKeyReader(
            coversPage: coversPage,
            pageHasDraft: { Self.draft(of: workspace, in: contextDrafts)?.hasWorkForSaveKey == true }
        ) { target in
            switch target {
            case .page:
                guard let draft = Self.draft(of: workspace, in: contextDrafts) else { return }
                WorkspaceContextSaver(workspace: workspace, modelContext: modelContext).saveForKey(draft)
            case .shelf:
                guard let document = shelf.document(withID: documentID),
                      document.canBeSaved, document.isDirty else { return }
                shelf.saveDocument(documentID)
            }
        }
        .accessibilityHidden(true)
    }

    /// The text of the page that ⌘S saves. In an archived workspace the page
    /// shows the saved text, and a draft with changes waits for the restore.
    static func draft(of workspace: Workspace, in drafts: WorkspaceContextDraftStore) -> WorkspaceContextDraft? {
        workspace.isLive && !workspace.isArchived ? drafts.draft(for: workspace) : nil
    }
}

private struct WorkspaceShellSaveKeyReader: NSViewRepresentable {
    let coversPage: Bool
    let pageHasDraft: () -> Bool
    let onSave: (WorkspaceShellSaveTarget) -> Void

    func makeNSView(context: Context) -> WorkspaceShellSaveKeyView { WorkspaceShellSaveKeyView() }
    func updateNSView(_ nsView: WorkspaceShellSaveKeyView, context: Context) {
        nsView.coversPage = coversPage
        nsView.pageHasDraft = pageHasDraft
        nsView.onSave = onSave
    }
    static func dismantleNSView(_ nsView: WorkspaceShellSaveKeyView, coordinator: ()) { nsView.stop() }
}

@MainActor
final class WorkspaceShellSaveKeyView: NSView {
    var coversPage = false
    var pageHasDraft: () -> Bool = { false }
    var onSave: ((WorkspaceShellSaveTarget) -> Void)?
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

    private func takes(_ event: NSEvent) -> Bool {
        guard let window, event.window === window, window.attachedSheet == nil,
              event.charactersIgnoringModifiers?.lowercased() == "s",
              event.modifierFlags.intersection([.command, .option, .control, .shift]) == .command else { return false }
        if let text = window.firstResponder as? NSTextView, text.hasMarkedText() {
            // Ends what an input method composes and keeps it, as the page's own
            // Save does. The owner of the text learns about a change from
            // `didChangeText`, and ending a composition does not send it.
            text.unmarkText()
            text.inputContext?.discardMarkedText()
            text.didChangeText()
        }
        let focused = window.firstResponder as? NSView
        onSave?(.resolve(
            focus: focused.map { $0.convert($0.visibleRect, to: nil) },
            shelf: convert(bounds, to: nil),
            coversPage: coversPage,
            pageHasDraft: pageHasDraft()
        ))
        return true
    }
}
