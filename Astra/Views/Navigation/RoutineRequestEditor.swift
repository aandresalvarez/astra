import AppKit
import SwiftUI

/// The request of a routine: plain text that grows with its lines up to a
/// limit, and has an undo history of its own.
///
/// It is not a `TextField`: Return makes a new line here, and an undo has to
/// reach the text that is saved (`PlainTextEditorCoordinator`).
struct RoutineRequestEditor: View {
    let label: String
    var hint = ""
    @Binding var text: String
    var isEditable = true
    var lines = 2...12
    var startsWithCursor = false

    var body: some View {
        RoutineTextView(
            text: $text, label: label, hint: hint, isEditable: isEditable, lines: lines, startsWithCursor: startsWithCursor
        )
        .overlay(alignment: .topLeading) {
            if text.isEmpty {
                Text(hint)
                    .font(Stanford.ui(15))
                    .foregroundStyle(Stanford.textTertiary)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
    }
}

private struct RoutineTextView: NSViewRepresentable {
    @Binding var text: String
    let label: String
    let hint: String
    let isEditable: Bool
    let lines: ClosedRange<Int>
    let startsWithCursor: Bool

    func makeCoordinator() -> RoutineTextCoordinator { RoutineTextCoordinator(text: $text) }

    func makeNSView(context: Context) -> NSScrollView {
        let textView = context.coordinator.makeTextView()
        textView.setAccessibilityLabel(label)
        textView.setAccessibilityPlaceholderValue(hint)
        let scrollView = NSScrollView()
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        // A text that fits leaves the wheel to the page.
        scrollView.verticalScrollElasticity = .none
        scrollView.documentView = textView
        updateNSView(scrollView, context: context)
        if startsWithCursor {
            // It is in its window only after this.
            DispatchQueue.main.async { [weak textView] in
                guard let textView, let window = textView.window, window.attachedSheet == nil else { return }
                window.makeFirstResponder(textView)
            }
        }
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.text = $text
        context.coordinator.show(text, isEditable: isEditable)
        (context.coordinator.textView as? ShelfDocumentTextView)?.isCovered = context.environment.isCoveredByShelf
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSScrollView, context: Context) -> CGSize? {
        guard let width = proposal.width, width > 0, width < 100_000 else { return nil }
        return CGSize(width: width, height: context.coordinator.height(forWidth: width, lines: lines))
    }

    static func dismantleNSView(_ scrollView: NSScrollView, coordinator: RoutineTextCoordinator) {
        coordinator.detach()
        scrollView.documentView = nil
    }
}

private final class RoutineTextCoordinator: PlainTextEditorCoordinator {
    private let storage = NSTextStorage()
    /// Measures a width without touching the text on screen.
    private let ruler = NSLayoutManager()
    private let rulerContainer = NSTextContainer(size: .zero)

    private static var attributes: [NSAttributedString.Key: Any] {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 3
        return [.font: Stanford.nsFont(15), .foregroundColor: NSColor.labelColor, .paragraphStyle: paragraph]
    }

    func makeTextView() -> NSTextView {
        let layoutManager = NSLayoutManager()
        storage.addLayoutManager(layoutManager)
        let container = NSTextContainer(size: NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        container.widthTracksTextView = true
        layoutManager.addTextContainer(container)
        storage.addLayoutManager(ruler)
        rulerContainer.lineFragmentPadding = 0
        ruler.addTextContainer(rulerContainer)

        let view = ShelfDocumentTextView(frame: .zero, textContainer: container)
        view.delegate = self
        view.selectedTextAttributes = Stanford.textSelectionAttributes
        view.isRichText = false
        view.importsGraphics = false
        view.drawsBackground = false
        view.textContainerInset = .zero
        view.minSize = .zero
        view.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        view.isVerticallyResizable = true
        view.isHorizontallyResizable = false
        view.autoresizingMask = [.width]
        view.insertionPointColor = .labelColor
        view.isAutomaticQuoteSubstitutionEnabled = false
        view.isAutomaticDashSubstitutionEnabled = false
        view.isAutomaticTextReplacementEnabled = false
        view.isAutomaticSpellingCorrectionEnabled = false
        view.isContinuousSpellCheckingEnabled = false
        view.typingAttributes = Self.attributes
        textView = view
        return view
    }

    func show(_ text: String, isEditable: Bool) {
        guard let textView else { return }
        isApplyingExternalChange = true
        defer { isApplyingExternalChange = false }
        if textView.string != text {
            let cursor = min(textView.selectedRange().location, (text as NSString).length)
            // The steps before belong to another text.
            clearUndoActions()
            textView.string = text
            storage.setAttributes(Self.attributes, range: NSRange(location: 0, length: storage.length))
            clearUndoActions()
            textView.setSelectedRange(NSRange(location: cursor, length: 0))
            textView.enclosingScrollView?.invalidateIntrinsicContentSize()
        }
        textView.isEditable = isEditable
        textView.allowsUndo = isEditable
        textView.typingAttributes = Self.attributes
    }

    func height(forWidth width: CGFloat, lines: ClosedRange<Int>) -> CGFloat {
        if abs(rulerContainer.size.width - width) > 0.5 {
            rulerContainer.size = NSSize(width: width, height: .greatestFiniteMagnitude)
        }
        ruler.ensureLayout(for: rulerContainer)
        let line = ruler.defaultLineHeight(for: Stanford.nsFont(15)) + 3
        let text = ceil(ruler.usedRect(for: rulerContainer).height)
        return min(max(text, ceil(line * CGFloat(lines.lowerBound))), ceil(line * CGFloat(lines.upperBound)))
    }

    /// Runs after each edit, also after an undo.
    override func applyHighlighting() {
        textView?.enclosingScrollView?.invalidateIntrinsicContentSize()
    }

    /// Tab goes to the next control, as in the other fields of the page.
    func textView(_ textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.insertTab(_:)): textView.window?.selectNextKeyView(nil)
        case #selector(NSResponder.insertBacktab(_:)): textView.window?.selectPreviousKeyView(nil)
        default: return false
        }
        return true
    }
}
