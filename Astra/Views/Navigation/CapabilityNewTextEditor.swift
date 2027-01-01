import AppKit
import SwiftUI

/// The field for what tasks should know. It is as tall as its text, so the page
/// scrolls and not a small box in it: a long text is read and changed as in a
/// document.
struct CapabilityNewTextEditor: View {
    let label: String
    let prompt: String
    let minimumLines: Int
    @Binding var text: String
    /// A text that ASTRA wrote. It arrives as one step of typing, so Undo takes
    /// it away.
    var firstDraft: String?
    /// The cursor comes here as ASTRA starts to write: typing then stops it, and
    /// Undo is for this text and not for the field before it.
    var isBeingWritten = false

    var body: some View {
        CapabilityNewTextView(
            label: label, prompt: prompt, minimumLines: minimumLines, text: $text, firstDraft: firstDraft,
            isBeingWritten: isBeingWritten
        )
            .overlay(alignment: .topLeading) {
                if text.isEmpty {
                    Text(prompt)
                        .font(Stanford.ui(15))
                        .lineSpacing(CapabilityNewTextView.lineSpacing)
                        .foregroundStyle(Stanford.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
    }
}

struct CapabilityNewTextView: NSViewRepresentable {
    static let lineSpacing: CGFloat = 3

    let label: String
    let prompt: String
    let minimumLines: Int
    @Binding var text: String
    var firstDraft: String?
    var isBeingWritten = false

    func makeCoordinator() -> Coordinator { Coordinator(text: $text) }

    func makeNSView(context: Context) -> CapabilityNewNSTextView {
        let view = CapabilityNewNSTextView.make()
        view.delegate = context.coordinator
        view.setAccessibilityLabel(label)
        view.setAccessibilityIdentifier("CapabilityInstructions")
        context.coordinator.textView = view
        // What was here before is no step of typing, also a first draft that the
        // person comes back to.
        context.coordinator.isApplyingExternalChange = true
        view.replaceText(with: text)
        context.coordinator.isApplyingExternalChange = false
        context.coordinator.clearUndoActions()
        updateNSView(view, context: context)
        return view
    }

    func updateNSView(_ view: CapabilityNewNSTextView, context: Context) {
        let coordinator = context.coordinator
        coordinator.text = $text
        view.isEditable = context.environment.isEnabled
        view.setAccessibilityPlaceholderValue(prompt)
        coordinator.show(isBeingWritten: isBeingWritten)
        guard view.string != text else { return }
        coordinator.isApplyingExternalChange = true
        defer { coordinator.isApplyingExternalChange = false }
        if text == firstDraft, view.string.isEmpty, view.isEditable {
            view.insertAsTyped(text)
        } else {
            // A step from before would cut characters out of the new text.
            coordinator.clearUndoActions()
            view.replaceText(with: text)
            coordinator.clearUndoActions()
        }
        view.textHeightChanged()
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: CapabilityNewNSTextView, context: Context) -> CGSize? {
        guard let width = proposal.width, width > 0, width < 100_000 else { return nil }
        return CGSize(width: width, height: max(nsView.height(ofLines: minimumLines), nsView.textHeight(forWidth: width)))
    }

    static func dismantleNSView(_ view: CapabilityNewNSTextView, coordinator: Coordinator) { coordinator.detach() }

    final class Coordinator: PlainTextEditorCoordinator {
        private var isBeingWritten = false

        /// Not inside the update of the page, which also has a say about the
        /// cursor.
        func show(isBeingWritten: Bool) {
            guard isBeingWritten != self.isBeingWritten else { return }
            self.isBeingWritten = isBeingWritten
            guard isBeingWritten else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.isBeingWritten, let textView else { return }
                textView.window?.makeFirstResponder(textView)
            }
        }

        /// Called after every change, also after Undo and Redo.
        override func applyHighlighting() { (textView as? CapabilityNewNSTextView)?.textHeightChanged() }

        /// Tab goes on to the next field, and Escape only puts the cursor away:
        /// it never takes the text.
        func textView(_ textView: NSTextView, doCommandBy command: Selector) -> Bool {
            switch command {
            case #selector(NSResponder.insertTab(_:)): textView.window?.selectNextKeyView(nil)
            case #selector(NSResponder.insertBacktab(_:)): textView.window?.selectPreviousKeyView(nil)
            case #selector(NSResponder.cancelOperation(_:)): textView.window?.makeFirstResponder(nil)
            default: return false
            }
            return true
        }
    }
}

final class CapabilityNewNSTextView: NSTextView {
    /// The view does not own its storage by itself.
    private var storage: NSTextStorage?
    private var measuredHeight: CGFloat = 0
    private var showsCursorAfterResize = false

    static func make() -> CapabilityNewNSTextView {
        let storage = NSTextStorage()
        let layoutManager = NSLayoutManager()
        storage.addLayoutManager(layoutManager)
        let container = NSTextContainer(size: NSSize(width: 600, height: CGFloat.greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        // The width comes with the size. A container that follows the view would
        // lay out the whole text once at the width of a view with no size yet.
        container.widthTracksTextView = false
        layoutManager.addTextContainer(container)

        let view = CapabilityNewNSTextView(frame: .zero, textContainer: container)
        view.storage = storage
        view.isRichText = false
        view.importsGraphics = false
        view.allowsUndo = true
        view.usesFindBar = true
        view.isIncrementalSearchingEnabled = true
        view.drawsBackground = false
        view.textContainerInset = .zero
        view.isVerticallyResizable = false
        view.isHorizontallyResizable = false
        view.selectedTextAttributes = Stanford.textSelectionAttributes
        view.insertionPointColor = .labelColor
        view.isAutomaticQuoteSubstitutionEnabled = false
        view.isAutomaticDashSubstitutionEnabled = false
        view.isAutomaticTextReplacementEnabled = false
        view.isAutomaticSpellingCorrectionEnabled = false
        view.isContinuousSpellCheckingEnabled = false
        view.font = Stanford.nsFont(15)
        view.typingAttributes = look
        return view
    }

    private static var look: [NSAttributedString.Key: Any] {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = CapabilityNewTextView.lineSpacing
        return [.font: Stanford.nsFont(15), .foregroundColor: NSColor.labelColor, .paragraphStyle: paragraph]
    }

    func replaceText(with text: String) {
        let selection = selectedRange()
        string = text
        let length = (text as NSString).length
        textStorage?.setAttributes(Self.look, range: NSRange(location: 0, length: length))
        typingAttributes = Self.look
        setSelectedRange(NSRange(location: min(selection.location, length), length: 0))
    }

    /// One step for Undo, and not a part of what was typed before it.
    func insertAsTyped(_ text: String) {
        breakUndoCoalescing()
        insertText(text, replacementRange: NSRange(location: 0, length: 0))
        breakUndoCoalescing()
    }

    // MARK: Height

    func height(ofLines count: Int) -> CGFloat {
        let font = Stanford.nsFont(15)
        let line = layoutManager?.defaultLineHeight(for: font) ?? font.pointSize
        return ceil((line + CapabilityNewTextView.lineSpacing) * CGFloat(count))
    }

    func textHeight(forWidth width: CGFloat) -> CGFloat {
        setTextWidth(width)
        measuredHeight = laidOutHeight
        return measuredHeight
    }

    private var laidOutHeight: CGFloat {
        guard let container = textContainer, let layoutManager else { return 0 }
        layoutManager.ensureLayout(for: container)
        return ceil(layoutManager.usedRect(for: container).height)
    }

    private func setTextWidth(_ width: CGFloat) {
        guard let container = textContainer, width > 0, abs(container.size.width - width) > 0.5 else { return }
        container.size = NSSize(width: width, height: .greatestFiniteMagnitude)
    }

    /// The page learns the new height in its next layout, and the cursor may be
    /// on a line that is not there yet.
    func textHeightChanged() {
        guard abs(laidOutHeight - measuredHeight) > 0.5 else { return }
        showsCursorAfterResize = window?.firstResponder === self
        invalidateIntrinsicContentSize()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        // SwiftUI may have asked about another width in between.
        setTextWidth(newSize.width)
        guard showsCursorAfterResize else { return }
        showsCursorAfterResize = false
        // The page itself gets its new height after its fields.
        DispatchQueue.main.async { [weak self] in
            guard let self, window?.firstResponder === self else { return }
            scrollRangeToVisible(selectedRange())
        }
    }
}
