import AppKit
import SwiftUI

/// Keeps the binding of a plain-text `NSTextView` editor equal to the text on
/// screen, through typing, undo and redo. An editor that styles its text
/// subclasses this and overrides `applyHighlighting()`.
class PlainTextEditorCoordinator: NSObject, NSTextViewDelegate {
    var text: Binding<String>
    weak var textView: NSTextView?
    var isApplyingExternalChange = false

    /// The editor's own history rather than the window's. AppKit registers
    /// text edits against the text storage, not the view, so in a shared
    /// manager `removeAllActions(withTarget: textView)` removes nothing and
    /// old steps would later cut characters out of a replaced text.
    private let editorUndoManager = UndoManager()

    init(text: Binding<String>) {
        self.text = text
        super.init()
        // With TextKit 2, NSTextView changes its text on undo and redo
        // without sending `textDidChange`, so the binding (what is saved or
        // run) would keep the text from before the undo.
        for name in [Notification.Name.NSUndoManagerDidUndoChange, .NSUndoManagerDidRedoChange] {
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(undoManagerDidChangeText),
                name: name,
                object: editorUndoManager
            )
        }
    }

    func undoManager(for view: NSTextView) -> UndoManager? {
        editorUndoManager
    }

    func textDidChange(_ notification: Notification) {
        publishEditedText()
    }

    @objc private func undoManagerDidChangeText(_ notification: Notification) {
        publishEditedText()
    }

    private func publishEditedText() {
        guard !isApplyingExternalChange, let textView else { return }
        if text.wrappedValue != textView.string {
            text.wrappedValue = textView.string
        }
        applyHighlighting()
    }

    /// Restyles the current text. A plain editor has nothing to restyle.
    func applyHighlighting() {}

    func clearUndoActions() {
        editorUndoManager.removeAllActions()
    }

    func detach() {
        guard let textView else { return }
        clearUndoActions()
        textView.delegate = nil
        textView.allowsUndo = false
        self.textView = nil
    }
}
