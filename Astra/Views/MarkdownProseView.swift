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

    /// Text that is not part of the running prose, set the same way: a table
    /// cell, with its inline marks, or a code block.
    static func text(
        _ content: AttributedString,
        font: NSFont,
        color: NSColor? = nil,
        alignment: NSTextAlignment = .left,
        lineSpacing: CGFloat = 0,
        isOneLine: Bool = false,
        style: MarkdownProseStyle
    ) -> NSAttributedString {
        let result = NSMutableAttributedString(attributedString: inline(content, font: font, style: style))
        let paragraphStyle = NSMutableParagraphStyle()
        paragraphStyle.alignment = alignment
        paragraphStyle.lineSpacing = lineSpacing
        if isOneLine { paragraphStyle.lineBreakMode = .byTruncatingTail }
        let whole = NSRange(location: 0, length: result.length)
        result.addAttribute(.paragraphStyle, value: paragraphStyle, range: whole)
        if let color { result.addAttribute(.foregroundColor, value: color, range: whole) }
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
/// time. A code block and a table cell are each one of these too, and a
/// selection that begins in one runs on into the others of its conversation
/// (`ConversationSelectionReach`).
struct MarkdownProseView: NSViewRepresentable {
    let prose: NSAttributedString
    let linkColor: NSColor
    /// The whole message this text is part of, for "Copy Message".
    var message: String?
    /// Set for a table cell, so a selection crosses a table row by row.
    var cell: ConversationSelectionSpan.Cell?
    /// More to copy from the text's menu: the whole table a cell is in.
    var copyOffers: [MarkdownProseCopyOffer] = []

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
        view.selectionCell = cell
        view.copyOffers = copyOffers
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
    var copyOffers: [MarkdownProseCopyOffer] = []
    var selectionCell: ConversationSelectionSpan.Cell?
    /// Told when the selection changes, so the conversation can offer to quote
    /// it. Its texts are the ones a selection that begins here can run into.
    weak var selectionObserver: ConversationSelection? {
        didSet {
            guard oldValue !== selectionObserver else { return }
            oldValue?.reach.remove(self)
            selectionObserver?.reach.add(self)
        }
    }
    /// The part of a selection that began in another text. Drawn like a
    /// selection; this view's own selection stays empty.
    private(set) var reachRange: NSRange?
    private var isTrackingMouse = false
    private var dragPointer: NSPoint?
    private var dragGranularity = NSSelectionGranularity.selectByCharacter
    /// What the press itself selected: the place a drag began, or the word or
    /// paragraph a double or triple click took.
    private var dragAnchorRange: NSRange?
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
        // As part of a selection that began elsewhere, the text that holds it
        // tells. Asked before the part is cut to the new text: a text that
        // lost all of its part is no longer covered, and what the quote
        // button would insert has changed all the same.
        let holder = selectionObserver?.reach.covers(self) == true ? selectionObserver?.reach.anchor : nil
        if let reach = reachRange, reach.upperBound > storage.length {
            reachRange = reach.location < storage.length
                ? NSRange(location: reach.location, length: storage.length - reach.location) : nil
        }
        isReplacingText = false
        if selection.length > 0 || holder != nil {
            DispatchQueue.main.async { [weak self, weak holder] in
                guard let self, let changed = holder ?? (selection.length > 0 ? self : nil) else { return }
                self.selectionObserver?.selectionChanged(in: changed)
            }
        }
    }

    /// The selection as it would be copied: this text's own, with the parts
    /// in other texts when the selection began here and runs on into them.
    var selectedPlainText: String {
        let own = plainText(in: selectedRange())
        guard let reach = selectionObserver?.reach, reach.anchor === self else { return own }
        return reach.text(anchorText: own)
    }

    /// The part of this text a selection that began elsewhere covers.
    var reachPlainText: String {
        reachRange.map(plainText(in:)) ?? ""
    }

    private func plainText(in range: NSRange) -> String {
        guard range.length > 0, let storage = textStorage, range.upperBound <= storage.length else { return "" }
        return MarkdownProseComposer.plainText(of: storage.attributedSubstring(from: range))
    }

    private var extendsIntoOtherTexts: Bool {
        selectionObserver?.reach.extends(from: self) == true
    }

    // MARK: - A selection across texts

    /// Shows `reach` of this text as part of a selection that began in
    /// another. Returns whether what is shown changed.
    @discardableResult
    func setReach(
        _ reach: ConversationSelectionSpan.Reach?,
        windowPoint: NSPoint = .zero,
        granularity: NSSelectionGranularity = .selectByCharacter
    ) -> Bool {
        let length = textStorage?.length ?? 0
        var range: NSRange?
        switch reach {
        case nil, .some(.none):
            range = nil
        case .whole:
            // A cell with no text still holds its place in the row.
            range = length > 0 || selectionCell != nil ? NSRange(location: 0, length: length) : nil
        case .upToPointer:
            let end = NSMaxRange(selectionRange(
                forProposedRange: NSRange(location: characterIndex(atWindowPoint: windowPoint), length: 0),
                granularity: granularity
            ))
            range = end > 0 ? NSRange(location: 0, length: min(end, length)) : nil
        case .fromPointer:
            let start = selectionRange(
                forProposedRange: NSRange(location: characterIndex(atWindowPoint: windowPoint), length: 0),
                granularity: granularity
            ).location
            range = start < length ? NSRange(location: start, length: length - start) : nil
        }
        guard range != reachRange else { return false }
        reachRange = range
        needsDisplay = true
        return true
    }

    /// The insertion point nearest a window point, read from this text's own
    /// layout. `characterIndexForInsertion(at:)` first asks the window which
    /// view is under the point, a walk through the whole conversation, and
    /// AppKit already pays for one such walk on every step of a drag.
    private func characterIndex(atWindowPoint point: NSPoint) -> Int {
        let length = textStorage?.length ?? 0
        guard length > 0, let layoutManager, let textContainer, let string = textStorage?.string as NSString? else { return 0 }
        let local = convert(point, from: nil)
        let origin = textContainerOrigin
        // A cell is as tall as its text and its row as tall as the tallest
        // cell: level with a neighbour's second line the pointer is under
        // this text, where the layout answers with the text's end. The
        // nearest line is meant, and the place along it.
        let lines = layoutManager.usedRect(for: textContainer)
        var y = local.y - origin.y
        if lines.height > 1 { y = min(max(y, lines.minY + 0.5), lines.maxY - 0.5) }
        var fraction: CGFloat = 0
        let index = layoutManager.characterIndex(
            for: NSPoint(x: local.x - origin.x, y: y),
            in: textContainer,
            fractionOfDistanceBetweenInsertionPoints: &fraction
        )
        guard index < length else { return length }
        // Past the end of a line the nearest character is its line break:
        // the insertion point is before the break, not on the next line.
        let isLineBreak = [0x0A, 0x0D, 0x2028, 0x2029].contains(string.character(at: index))
        // A whole character, never half of an emoji's pair.
        let character = string.rangeOfComposedCharacterSequence(at: index)
        return min(fraction > 0.5 && !isLineBreak ? NSMaxRange(character) : character.location, length)
    }

    /// The fill of the part of a selection that began in another text. A
    /// window that is not key shows its selection in grey, and so does this.
    static func reachFillColor(isKeyWindow: Bool) -> NSColor {
        isKeyWindow ? Stanford.textSelectionNSColor : .unemphasizedSelectedTextBackgroundColor
    }

    /// AppKit tracks a drag inside `mouseDown` and reports every step of it
    /// through `setSelectedRanges`, also once the pointer has left this view.
    /// That is where the selection is carried on into the other texts.
    override func mouseDown(with event: NSEvent) {
        guard selectionObserver != nil else { return super.mouseDown(with: event) }
        dragPointer = event.locationInWindow
        dragGranularity = .selectByCharacter
        // A shift-click extends what is selected: its other end is AppKit's to keep.
        dragAnchorRange = event.modifierFlags.contains(.shift) ? nil : super.selectionRange(
            forProposedRange: NSRange(location: characterIndex(atWindowPoint: event.locationInWindow), length: 0),
            granularity: Self.granularity(forClickCount: event.clickCount)
        )
        isTrackingMouse = true
        defer { isTrackingMouse = false }
        super.mouseDown(with: event)
    }

    override func selectionRange(forProposedRange proposedCharRange: NSRange, granularity: NSSelectionGranularity) -> NSRange {
        // A double click selects by word and a triple click by paragraph;
        // the other texts follow the same rule.
        if isTrackingMouse { dragGranularity = granularity }
        return super.selectionRange(forProposedRange: proposedCharRange, granularity: granularity)
    }

    override func setSelectedRanges(_ ranges: [NSValue], affinity: NSSelectionAffinity, stillSelecting: Bool) {
        guard let reach = selectionObserver?.reach, !isReplacingText else {
            return super.setSelectedRanges(ranges, affinity: affinity, stillSelecting: stillSelecting)
        }
        guard isTrackingMouse else {
            // The selection moved some other way (the keyboard, Select All,
            // giving up focus): what a drag reached no longer belongs to it.
            if reach.anchor === self, ranges != selectedRanges { reach.clear() }
            return super.setSelectedRanges(ranges, affinity: affinity, stillSelecting: stillSelecting)
        }
        let step = reach.extend(from: self, toWindowPoint: currentDragPointer(), granularity: dragGranularity)
        var ranges = ranges
        if ranges.count == 1, step.anchorSide != .inside {
            // Past this text, the selection runs to its end (or from its
            // start). AppKit stops at the edge of the line the pointer is
            // level with, which in a table row is not the end of the cell.
            ranges = [NSValue(range: Self.rangePastText(
                from: dragAnchorRange ?? ranges[0].rangeValue,
                side: step.anchorSide,
                length: textStorage?.length ?? 0
            ))]
        }
        let unchanged = ranges == selectedRanges
        super.setSelectedRanges(ranges, affinity: affinity, stillSelecting: stillSelecting)
        // The delegate hears only when this view's own range changed.
        if unchanged, step.changed { selectionObserver?.selectionChanged(in: self) }
    }

    static func granularity(forClickCount clicks: Int) -> NSSelectionGranularity {
        clicks >= 3 ? .selectByParagraph : clicks == 2 ? .selectByWord : .selectByCharacter
    }

    /// This text's own selection once the pointer has left it for a later
    /// text (`.after`) or an earlier one (`.before`): from where the drag
    /// began to the text's end, or from its start. AppKit's own proposal
    /// cannot be used for that end: level with another line of this text, it
    /// runs from that line, which may lie on the far side of the beginning.
    static func rangePastText(from anchor: NSRange, side: ConversationSelectionSpan.Side, length: Int) -> NSRange {
        let start = min(max(anchor.location, 0), length)
        let end = min(max(NSMaxRange(anchor), 0), length)
        return side == .after
            ? NSRange(location: start, length: length - start)
            : NSRange(location: 0, length: end)
    }

    /// Where the pointer is in the drag being tracked. A timer event, which
    /// AppKit sends while it scrolls during a drag, carries no position: the
    /// pointer is where the last mouse event left it.
    private func currentDragPointer() -> NSPoint {
        if let event = NSApplication.shared.currentEvent, event.windowNumber == window?.windowNumber,
           [.leftMouseDown, .leftMouseDragged, .leftMouseUp].contains(event.type) {
            dragPointer = event.locationInWindow
        }
        return dragPointer ?? window?.mouseLocationOutsideOfEventStream ?? .zero
    }

    override func draw(_ dirtyRect: NSRect) {
        if let range = reachRange, range.length > 0, let layoutManager, let textContainer {
            let glyphs = layoutManager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            let origin = textContainerOrigin
            Self.reachFillColor(isKeyWindow: window?.isKeyWindow == true).setFill()
            layoutManager.enumerateEnclosingRects(
                forGlyphRange: glyphs, withinSelectedGlyphRange: glyphs, in: textContainer
            ) { rect, _ in
                rect.offsetBy(dx: origin.x, dy: origin.y).fill(using: .sourceOver)
            }
        }
        super.draw(dirtyRect)
    }

    /// A right click makes the text under it first responder, which ends the
    /// selection in the text the drag began in. On a text that selection
    /// covers, the menu acts on the selection and leaves it in place.
    override func rightMouseDown(with event: NSEvent) {
        guard let observer = selectionObserver, observer.reach.covers(self) else {
            return super.rightMouseDown(with: event)
        }
        let menu = NSMenu()
        menu.addItem(menuItem("Copy", #selector(copySelectionAcrossTexts(_:))))
        addMessageItems(to: menu, at: 1, quotes: observer.canQuote)
        NSMenu.popUpContextMenu(menu, with: event, for: self)
    }

    @objc private func copySelectionAcrossTexts(_ sender: Any?) {
        let text = selectionObserver?.reach.anchor?.selectedPlainText ?? ""
        guard !text.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    override func copy(_ sender: Any?) {
        // With the drag begun at this text's very end, its own selection is
        // empty and AppKit would copy nothing.
        guard extendsIntoOtherTexts, selectedRange().length == 0 else { return super.copy(sender) }
        copySelectionAcrossTexts(sender)
    }

    override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(NSText.copy(_:)), extendsIntoOtherTexts { return true }
        return super.validateUserInterfaceItem(item)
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

    /// Select All is this text alone. When a selection that runs on into
    /// other texts already covers the whole of this one, the range does not
    /// change and nothing else would end the parts in the others.
    override func selectAll(_ sender: Any?) {
        guard let observer = selectionObserver, observer.reach.anchor === self else {
            return super.selectAll(sender)
        }
        observer.reach.clear()
        super.selectAll(sender)
        observer.selectionChanged(in: self)
    }

    /// A selection belongs to the text the reader is working in: starting one
    /// in another answer ends this one.
    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        guard resigned else { return resigned }
        if selectedRange().length > 0 {
            setSelectedRange(NSRange(location: selectedRange().location, length: 0))
        }
        if let observer = selectionObserver, observer.reach.anchor === self {
            // Its own selection may have been empty: the drag began at its end.
            observer.reach.clear()
            observer.selectionChanged(in: self)
        }
        return resigned
    }

    func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
        let url = (link as? URL) ?? (link as? String).flatMap(URL.init(string:))
        guard let url, let openLink else { return false }
        openLink(url)
        return true
    }

    /// The text menu, with the whole message one click away.
    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = super.menu(for: event)
        guard let menu else { return menu }
        let copyIndex = menu.indexOfItem(withTarget: nil, andAction: #selector(NSText.copy(_:)))
        addMessageItems(
            to: menu,
            at: copyIndex >= 0 ? copyIndex + 1 : 0,
            quotes: selectionObserver?.onQuote != nil && selectionObserver?.isReplyAvailable == true
                && !selectedPlainText.isEmpty
        )
        return menu
    }

    private func menuItem(_ title: String, _ action: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        return item
    }

    private func addMessageItems(to menu: NSMenu, at index: Int, quotes: Bool) {
        var index = index
        if let message, !message.isEmpty {
            menu.insertItem(menuItem("Copy Message", #selector(copyMessage(_:))), at: index)
            index += 1
        }
        if quotes {
            menu.insertItem(menuItem("Quote in Reply", #selector(quoteSelection(_:))), at: index)
            index += 1
        }
        for (offer, copyOffer) in copyOffers.enumerated() {
            let item = menuItem(copyOffer.title, #selector(copyOffered(_:)))
            item.tag = offer
            menu.insertItem(item, at: index)
            index += 1
        }
    }

    @objc private func copyOffered(_ sender: NSMenuItem) {
        guard copyOffers.indices.contains(sender.tag) else { return }
        let text = copyOffers[sender.tag].text()
        guard !text.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    @objc private func quoteSelection(_ sender: Any?) {
        // The selection may have begun in another text: that one holds it.
        guard let observer = selectionObserver else { return }
        observer.selectionChanged(in: observer.reach.covers(self) ? observer.reach.anchor ?? self : self)
        observer.quoteSelection()
    }

    @objc private func copyMessage(_ sender: Any?) {
        guard let message else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(message, forType: .string)
    }

    // Plain text only: rich text would carry the chat's colours into a
    // document, where light text on a white page cannot be read.
    override var writablePasteboardTypes: [NSPasteboard.PasteboardType] {
        selectedRange().length > 0 || extendsIntoOtherTexts ? [.string] : []
    }

    override func writeSelection(to pboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
        guard type == .string else { return false }
        let text = selectedPlainText
        guard !text.isEmpty else { return false }
        return pboard.setString(text, forType: .string)
    }
}

/// Something more a text's menu can copy.
struct MarkdownProseCopyOffer {
    let title: String
    /// Made when the reader asks for it.
    let text: () -> String
}
