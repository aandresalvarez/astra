import SwiftUI
import AppKit

/// One block of running text in an answer: a paragraph, a heading, a label or
/// a list item, with the space the renderer leaves above it.
struct MarkdownProseBlock {
    enum Kind: Equatable {
        case text
        case heading(level: Int)
        case label
        case listItem(depth: Int, marker: String)
    }

    let kind: Kind
    let content: AttributedString
    let spacingBefore: CGFloat
}

/// The faces, colours and measures the prose is set in. The renderer passes
/// the chat's own, so the text view reads like the SwiftUI text it replaces.
struct MarkdownProseStyle {
    var body: NSFont
    /// A list marker's face by depth.
    var listMarker: (Int) -> NSFont
    var label: NSFont
    var heading: (Int) -> NSFont
    var monospaced: (CGFloat) -> NSFont
    var text: NSColor
    var marker: NSColor
    var link: NSColor
    var inlineCodeBackground: NSColor
    var bodyLineSpacing: CGFloat
    var compactLineSpacing: CGFloat
}

enum MarkdownProseComposer {
    /// What a copy writes in place of a list item's marker column.
    static let copyTextKey = NSAttributedString.Key("astra.prose.copyText")

    static let markerColumnWidth: CGFloat = 24
    static let markerSpacing: CGFloat = 8
    static let depthIndent: CGFloat = 18

    static func attributedString(blocks: [MarkdownProseBlock], style: MarkdownProseStyle) -> NSAttributedString {
        let output = NSMutableAttributedString()
        // TextKit sets a paragraph's line spacing under its last line when
        // another paragraph follows; SwiftUI text does not. Taken off the
        // space above the next block, the two measure the same.
        var spacingAbove: CGFloat = 0
        // What the line break that ends the block before carries.
        var lineBreak: [NSAttributedString.Key: Any] = [:]
        for (index, block) in blocks.enumerated() {
            if index > 0 {
                output.append(NSAttributedString(string: "\n", attributes: lineBreak))
            }
            let before = index == 0 ? 0 : max(0, block.spacingBefore - spacingAbove)
            let piece = paragraph(block, spacingBefore: before, style: style)
            output.append(piece)
            lineBreak = lineBreakAttributes(after: piece, block: block, spacingBefore: before, style: style)
            spacingAbove = lineSpacing(for: block.kind, style: style)
        }
        return output
    }

    /// A block's line break continues its last character. A block with no
    /// text ("#" alone on a line) has none: its break carries the block's own
    /// face, so the empty line is as tall as the block would be. A copy writes
    /// the break as a break, never as the list marker it may follow.
    private static func lineBreakAttributes(
        after piece: NSAttributedString,
        block: MarkdownProseBlock,
        spacingBefore: CGFloat,
        style: MarkdownProseStyle
    ) -> [NSAttributedString.Key: Any] {
        var attributes: [NSAttributedString.Key: Any]
        if piece.length > 0 {
            attributes = piece.attributes(at: piece.length - 1, effectiveRange: nil)
        } else {
            let paragraphStyle = NSMutableParagraphStyle()
            paragraphStyle.lineSpacing = lineSpacing(for: block.kind, style: style)
            paragraphStyle.paragraphSpacingBefore = spacingBefore
            attributes = [.font: font(for: block.kind, style: style), .paragraphStyle: paragraphStyle]
        }
        attributes[copyTextKey] = nil
        attributes[.link] = nil
        return attributes
    }

    private static func font(for kind: MarkdownProseBlock.Kind, style: MarkdownProseStyle) -> NSFont {
        switch kind {
        case .text, .listItem: style.body
        case .heading(let level): style.heading(level)
        case .label: style.label
        }
    }

    private static func lineSpacing(for kind: MarkdownProseBlock.Kind, style: MarkdownProseStyle) -> CGFloat {
        switch kind {
        case .text: style.bodyLineSpacing
        case .listItem: style.compactLineSpacing
        case .heading, .label: 0
        }
    }

    private static func paragraph(_ block: MarkdownProseBlock, spacingBefore: CGFloat, style: MarkdownProseStyle) -> NSAttributedString {
        let font = font(for: block.kind, style: style)

        let paragraphStyle = NSMutableParagraphStyle()
        paragraphStyle.lineSpacing = lineSpacing(for: block.kind, style: style)
        paragraphStyle.paragraphSpacingBefore = spacingBefore
        let result = NSMutableAttributedString()

        if case .listItem(let depth, let marker) = block.kind {
            let indent = CGFloat(depth) * depthIndent
            let markerEdge = indent + markerColumnWidth
            let textEdge = markerEdge + markerSpacing
            paragraphStyle.tabStops = [
                NSTextTab(textAlignment: .right, location: markerEdge),
                NSTextTab(textAlignment: .left, location: textEdge)
            ]
            paragraphStyle.headIndent = textEdge
            result.append(NSAttributedString(string: "\t\(marker)\t", attributes: [
                .font: style.listMarker(depth),
                .foregroundColor: style.marker,
                copyTextKey: String(repeating: "  ", count: depth) + copyMarker(marker) + " "
            ]))
        }

        result.append(inline(block.content, font: font, style: style))
        // A line break inside a block stays inside its paragraph's spacing.
        let whole = NSRange(location: 0, length: result.length)
        result.addAttribute(.paragraphStyle, value: paragraphStyle, range: whole)
        let text = result.string as NSString
        var search = NSRange(location: 0, length: text.length)
        let continuation = paragraphStyle.mutableCopy() as! NSMutableParagraphStyle
        continuation.paragraphSpacingBefore = 0
        while true {
            let found = text.range(of: "\n", options: [], range: search)
            guard found.location != NSNotFound else { break }
            let rest = NSRange(location: found.upperBound, length: text.length - found.upperBound)
            result.addAttribute(.paragraphStyle, value: continuation, range: rest)
            search = rest
            if rest.length == 0 { break }
        }
        return result
    }

    private static func copyMarker(_ marker: String) -> String {
        marker.first?.isNumber == true ? marker : "-"
    }

    private static func inline(_ content: AttributedString, font: NSFont, style: MarkdownProseStyle) -> NSAttributedString {
        let result = NSMutableAttributedString()
        for run in content.runs {
            let intent = run.inlinePresentationIntent ?? []
            var runFont = font
            var attributes: [NSAttributedString.Key: Any] = [.foregroundColor: style.text]
            if intent.contains(.code) {
                runFont = style.monospaced(font.pointSize)
                attributes[.backgroundColor] = style.inlineCodeBackground
            }
            runFont = withTraits(runFont, bold: intent.contains(.stronglyEmphasized), italic: intent.contains(.emphasized))
            attributes[.font] = runFont
            if intent.contains(.strikethrough) {
                attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
            }
            if let link = run.link {
                attributes[.link] = link
            }
            result.append(NSAttributedString(string: String(content[run.range].characters), attributes: attributes))
        }
        return result
    }

    private static func withTraits(_ font: NSFont, bold: Bool, italic: Bool) -> NSFont {
        guard bold || italic else { return font }
        var converted = font
        if bold { converted = NSFontManager.shared.convert(converted, toHaveTrait: .boldFontMask) }
        if italic { converted = NSFontManager.shared.convert(converted, toHaveTrait: .italicFontMask) }
        return converted
    }

    /// The selection as plain text, with a list item's marker written the way
    /// it is typed ("- ", "1. ") instead of as the tabs that set its column.
    static func plainText(of selection: NSAttributedString) -> String {
        var output = ""
        selection.enumerateAttribute(copyTextKey, in: NSRange(location: 0, length: selection.length)) { value, range, _ in
            if let replacement = value as? String {
                // A selection that starts inside the marker still copies a whole one.
                output += replacement
            } else {
                output += selection.attributedSubstring(from: range).string
            }
        }
        return output
    }
}

/// Running text of an answer as one text view, so a selection can cross
/// paragraphs, headings and list items. Separate SwiftUI `Text`s each keep
/// their own selection, which is why a reader could copy one paragraph at a
/// time.
struct MarkdownProseView: NSViewRepresentable {
    let prose: NSAttributedString
    let linkColor: NSColor
    /// The whole message this text is part of, for "Copy Message".
    var message: String?

    func makeNSView(context: Context) -> MarkdownProseTextView {
        MarkdownProseTextView.make()
    }

    static func dismantleNSView(_ view: MarkdownProseTextView, coordinator: ()) {
        view.selectionObserver?.viewRemoved(view)
    }

    func updateNSView(_ view: MarkdownProseTextView, context: Context) {
        let openURL = context.environment.openURL
        view.openLink = { openURL($0) }
        view.linkTextAttributes = [.foregroundColor: linkColor, .cursor: NSCursor.pointingHand]
        view.message = message
        view.selectionObserver = context.environment.conversationSelection
        view.setProse(prose)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: MarkdownProseTextView, context: Context) -> CGSize? {
        nsView.setProse(prose)
        return nsView.proseSize(forWidth: proposal.width)
    }
}

final class MarkdownProseTextView: NSTextView, NSTextViewDelegate {
    var openLink: ((URL) -> Void)?
    var message: String?
    /// Told when the selection changes, so the conversation can offer to quote it.
    weak var selectionObserver: ConversationSelection?
    private var isReplacingText = false
    private var prose: NSAttributedString?
    private var measuredSizes: [CGFloat: CGSize] = [:]

    /// The width a size was measured without: the text unwrapped.
    private static let unwrapped: CGFloat = 0
    private static let unwrappedLayoutWidth: CGFloat = 100_000

    static func make() -> MarkdownProseTextView {
        let (storage, container) = makeTextStack()
        _ = storage
        let view = MarkdownProseTextView(frame: .zero, textContainer: container)
        view.isEditable = false
        view.isSelectable = true
        view.drawsBackground = false
        // The selection colour every other text surface in the app uses.
        view.selectedTextAttributes = Stanford.textSelectionAttributes
        view.textContainerInset = .zero
        view.isVerticallyResizable = false
        view.isHorizontallyResizable = false
        view.isAutomaticLinkDetectionEnabled = false
        view.isAutomaticDataDetectionEnabled = false
        view.displaysLinkToolTips = true
        view.allowsUndo = false
        view.delegate = view
        return view
    }

    /// TextKit 1: its measured size and its drawn lines come from the same
    /// layout manager type, so the two cannot disagree on where a line breaks.
    private static func makeTextStack() -> (NSTextStorage, NSTextContainer) {
        let storage = NSTextStorage()
        let layoutManager = NSLayoutManager()
        storage.addLayoutManager(layoutManager)
        let container = NSTextContainer(size: NSSize(width: unwrappedLayoutWidth, height: CGFloat.greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        layoutManager.addTextContainer(container)
        return (storage, container)
    }

    /// One measuring stack for every prose view. Measuring in a view's own
    /// container would leave it laid out at a width SwiftUI only asked about.
    private static let measuring = makeTextStack()

    func setProse(_ newProse: NSAttributedString) {
        // The renderer keeps one string per run of blocks, so an unchanged
        // answer is the same object on every layout pass.
        guard newProse !== prose, let storage = textStorage else { return }
        prose = newProse
        guard !storage.isEqual(to: newProse) else { return }
        let selection = selectedRange()
        // Replacing the text moves the selection twice, inside a layout pass:
        // the observer hears once, afterwards. It hears even when the range
        // survives, because the characters in it may have changed.
        isReplacingText = true
        storage.setAttributedString(newProse)
        measuredSizes.removeAll(keepingCapacity: true)
        // A live answer grows under a selection; keep what is still there.
        if selection.length > 0, selection.upperBound <= storage.length {
            setSelectedRange(selection)
        }
        isReplacingText = false
        if selection.length > 0 {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.selectionObserver?.selectionChanged(in: self)
            }
        }
    }

    /// The selection as it would be copied.
    var selectedPlainText: String {
        let range = selectedRange()
        guard range.length > 0, let storage = textStorage, range.upperBound <= storage.length else { return "" }
        return MarkdownProseComposer.plainText(of: storage.attributedSubstring(from: range))
    }

    func textViewDidChangeSelection(_ notification: Notification) {
        guard !isReplacingText else { return }
        selectionObserver?.selectionChanged(in: self)
    }

    /// The size of the text at a width; without a usable one, its size unwrapped.
    func proseSize(forWidth proposed: CGFloat?) -> CGSize {
        let width = proposed.flatMap { $0.isFinite && $0 >= 1 ? $0.rounded(.down) : nil }
        let key = width ?? Self.unwrapped
        if let size = measuredSizes[key] { return size }
        guard let prose else { return .zero }
        let (storage, container) = Self.measuring
        guard let layoutManager = container.layoutManager else { return .zero }
        storage.setAttributedString(prose)
        container.size = NSSize(width: width ?? Self.unwrappedLayoutWidth, height: CGFloat.greatestFiniteMagnitude)
        layoutManager.ensureLayout(for: container)
        let used = layoutManager.usedRect(for: container)
        // Hug the text like `Text` does: the widest line, never wider than asked.
        let size = CGSize(width: min(ceil(used.maxX), width ?? .greatestFiniteMagnitude), height: ceil(used.height))
        if measuredSizes.count >= 6 { measuredSizes.removeAll(keepingCapacity: true) }
        measuredSizes[key] = size
        return size
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        guard let container = textContainer, newSize.width > 0, container.size.width != newSize.width else { return }
        container.size = NSSize(width: newSize.width, height: CGFloat.greatestFiniteMagnitude)
    }

    /// A click selects in it; Tab passes over it, as it does over text.
    override var canBecomeKeyView: Bool { false }

    /// A selection belongs to the text the reader is working in: starting one
    /// in another answer ends this one.
    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned, selectedRange().length > 0 {
            setSelectedRange(NSRange(location: selectedRange().location, length: 0))
        }
        return resigned
    }

    func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
        let url = (link as? URL) ?? (link as? String).flatMap(URL.init(string:))
        guard let url, let openLink else { return false }
        openLink(url)
        return true
    }

    /// The text menu, with the whole message one click away: a selection
    /// stops at a table or a code block, and the message does not.
    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = super.menu(for: event)
        guard let menu, let message, !message.isEmpty else { return menu }
        let item = NSMenuItem(title: "Copy Message", action: #selector(copyMessage(_:)), keyEquivalent: "")
        item.target = self
        let copyIndex = menu.indexOfItem(withTarget: nil, andAction: #selector(NSText.copy(_:)))
        menu.insertItem(item, at: copyIndex >= 0 ? copyIndex + 1 : 0)
        if selectionObserver?.onQuote != nil, selectionObserver?.isReplyAvailable == true, !selectedPlainText.isEmpty {
            let quote = NSMenuItem(title: "Quote in Reply", action: #selector(quoteSelection(_:)), keyEquivalent: "")
            quote.target = self
            menu.insertItem(quote, at: (copyIndex >= 0 ? copyIndex + 1 : 0) + 1)
        }
        return menu
    }

    @objc private func quoteSelection(_ sender: Any?) {
        selectionObserver?.selectionChanged(in: self)
        selectionObserver?.quoteSelection()
    }

    @objc private func copyMessage(_ sender: Any?) {
        guard let message else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(message, forType: .string)
    }

    // Plain text only: rich text would carry the chat's colours into a
    // document, where light text on a white page cannot be read.
    override var writablePasteboardTypes: [NSPasteboard.PasteboardType] {
        selectedRange().length > 0 ? [.string] : []
    }

    override func writeSelection(to pboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
        guard type == .string, let storage = textStorage else { return false }
        let range = selectedRange()
        guard range.length > 0 else { return false }
        return pboard.setString(MarkdownProseComposer.plainText(of: storage.attributedSubstring(from: range)), forType: .string)
    }
}
