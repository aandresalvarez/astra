import AppKit
import SwiftUI

/// Under a shelf that has the whole window the keyboard must not come here:
/// Tab would lead to a text that the person does not see, and typing would
/// change it.
final class ShelfDocumentTextView: NSTextView {
    var isCovered = false {
        didSet {
            if isCovered, window?.firstResponder === self { window?.makeFirstResponder(nil) }
        }
    }

    override var acceptsFirstResponder: Bool { !isCovered && super.acceptsFirstResponder }

    /// Esc stays here. The text has no use for the key, and the window would give
    /// it to the button that stops the task beside it.
    override func cancelOperation(_ sender: Any?) {}
}

/// The plain-text source editor of a document in the shelf.
struct ShelfTextEditorView: NSViewRepresentable {
    @Binding var text: String
    let isEditable: Bool
    let wrapLines: Bool

    func makeCoordinator() -> PlainTextEditorCoordinator {
        PlainTextEditorCoordinator(text: $text)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true

        let textView = ShelfDocumentTextView()
        textView.selectedTextAttributes = Stanford.textSelectionAttributes
        textView.delegate = context.coordinator
        textView.isRichText = false
        textView.isSelectable = true
        textView.drawsBackground = false
        textView.allowsUndo = true
        textView.usesFindBar = true
        textView.isIncrementalSearchingEnabled = true
        textView.textContainerInset = NSSize(width: 18, height: 16)
        textView.minSize = NSSize(width: 0, height: 0)
        textView.maxSize = NSSize(
            width: CGFloat.greatestFiniteMagnitude,
            height: CGFloat.greatestFiniteMagnitude
        )
        textView.isVerticallyResizable = true
        textView.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        textView.textColor = .labelColor
        textView.insertionPointColor = .labelColor
        textView.backgroundColor = .clear
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isContinuousSpellCheckingEnabled = false

        scrollView.documentView = textView
        context.coordinator.textView = textView
        updateNSView(scrollView, context: context)
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        guard let textView = context.coordinator.textView else { return }

        context.coordinator.text = $text
        context.coordinator.isApplyingExternalChange = true
        if textView.string != text {
            let selectedRange = textView.selectedRange()
            context.coordinator.clearUndoActions()
            textView.string = text
            context.coordinator.clearUndoActions()
            textView.setSelectedRange(NSRange(
                location: min(selectedRange.location, (text as NSString).length),
                length: 0
            ))
        }

        textView.isEditable = isEditable
        textView.allowsUndo = isEditable
        if !isEditable {
            context.coordinator.clearUndoActions()
        }
        textView.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        textView.typingAttributes = [
            .font: NSFont.monospacedSystemFont(ofSize: 13, weight: .regular),
            .foregroundColor: NSColor.labelColor
        ]
        configureWrapping(for: textView, in: scrollView)
        context.coordinator.isApplyingExternalChange = false
        (textView as? ShelfDocumentTextView)?.isCovered = context.environment.isCoveredByShelf
    }

    static func dismantleNSView(_ scrollView: NSScrollView, coordinator: PlainTextEditorCoordinator) {
        coordinator.detach()
        scrollView.documentView = nil
    }

    private func configureWrapping(for textView: NSTextView, in scrollView: NSScrollView) {
        scrollView.hasHorizontalScroller = !wrapLines
        textView.isHorizontallyResizable = !wrapLines
        textView.autoresizingMask = wrapLines ? [.width] : [.width, .height]
        textView.textContainer?.widthTracksTextView = wrapLines
        textView.textContainer?.containerSize = NSSize(
            width: wrapLines ? scrollView.contentSize.width : CGFloat.greatestFiniteMagnitude,
            height: CGFloat.greatestFiniteMagnitude
        )
    }
}
