import AppKit
import SwiftUI
import Testing
@testable import ASTRA

/// An answer's running text is one text view per run of paragraphs, headings
/// and list items, so a selection can cross them. These pin what joins a run,
/// that the run sits where its blocks sat, and what a copy writes.
@Suite("Markdown prose selection")
@MainActor
struct MarkdownProseTests {
    private let answer = """
    ## Result

    Children are **abundant** as outpatients, see [the doc](https://example.test/doc).

    What changed downstream:

    - The draft is now `v3`.
    - The memory is corrected.

    ```sql
    select 1
    ```

    One open item remains.
    """

    @Test("Paragraphs, headings and list items that follow one another are one segment")
    func proseBlocksJoinUntilACodeBlock() {
        let blocks = MarkdownTextView.parse(answer)
        let segments = MarkdownTextView.makeSegments(blocks: blocks, prose: .chat, carriesControls: { _ in false })

        #expect(segments.map(Self.kind) == ["prose", "codeBlock", "prose"])
        let first = Self.prose(segments.first)?.string ?? ""
        #expect(first.contains("Result"))
        #expect(first.contains("abundant"))
        #expect(first.contains("The memory is corrected."))
        #expect(Self.prose(segments.last)?.string == "One open item remains.")
        #expect(segments.first?.id == "prose-0", "by position: a live answer keeps its text view as it grows")
    }

    @Test("A block with no text keeps its line, whether it comes first or between others")
    func emptyBlocksKeepTheirLine() throws {
        // "#" alone on a line parses as a heading with no text.
        let blocks = MarkdownTextView.parse("#\n\nHello")
        let segments = MarkdownTextView.makeSegments(blocks: blocks, prose: .chat, carriesControls: { _ in false })
        #expect(segments.compactMap(Self.prose).map(\.string).joined().hasSuffix("Hello"))

        let empty = MarkdownProseBlock(kind: .heading(level: 2), content: AttributedString(""), spacingBefore: 0)
        let text = MarkdownProseBlock(kind: .text, content: AttributedString("Hello"), spacingBefore: 8)
        let item = MarkdownProseBlock(kind: .listItem(depth: 0, marker: "•"), content: AttributedString(""), spacingBefore: 4)

        let leading = MarkdownProseComposer.attributedString(blocks: [empty, text], style: .chat)
        #expect(leading.string == "\nHello")
        let breakFont = try #require(leading.attribute(.font, at: 0, effectiveRange: nil) as? NSFont)
        #expect(breakFont == MarkdownProseStyle.chat.heading(2), "the empty line is as tall as its block")

        let between = MarkdownProseComposer.attributedString(blocks: [text, empty, empty, text], style: .chat)
        #expect(between.string == "Hello\n\n\nHello")

        // An item with no text ends in its marker: the break after it is still a break.
        let list = MarkdownProseComposer.attributedString(blocks: [item, text], style: .chat)
        #expect(MarkdownProseComposer.plainText(of: list) == "- \nHello")
    }

    @Test("A table copy writes a long bare address whole, and keeps a link's own label")
    func tableCopyKeepsLongAddresses() {
        let address = "https://example.test/exports/2026/quarterly/patients/summary-report-final.csv"
        #expect(address.count >= 58, "long enough to be drawn under a short label")
        #expect(String(MarkdownTextView.markdownAttributed(address).characters) != address)

        #expect(MarkdownTextView.plainCellText(address) == address)
        #expect(MarkdownTextView.plainCellText("See \(address) today") == "See \(address) today")
        #expect(MarkdownTextView.plainCellText("[the report](\(address))") == "the report")
        #expect(MarkdownTextView.plainCellText("[the **report**](https://example.test/report.csv)") == "the report")
        let query = "https://example.test/?token=abcdefghijklmnopqrstuvwxyz0123456789&file=summary_report_final.csv"
        #expect(query.count >= 58)
        #expect(MarkdownTextView.plainCellText(query) == query)
        #expect(MarkdownTextView.plainCellText("**12** rows in `patients`") == "12 rows in patients")
        #expect(MarkdownTextView.tabSeparatedText(rows: [["File", "Rows"], [address, "12"]]) == "File\tRows\n\(address)\t12")
    }

    @Test("Text that is not selectable, and a block with suggestion controls, are drawn block by block")
    func blocksWithControlsStayBlocks() {
        let blocks = MarkdownTextView.parse("First.\n\nSecond.\n\nThird.")
        let plain = MarkdownTextView.makeSegments(blocks: blocks, prose: nil, carriesControls: { _ in false })
        #expect(plain.map(Self.kind).allSatisfy { $0 != "prose" })
        #expect(plain.count == blocks.count)

        let controlled = blocks.first { $0.content == "Second." }
        let split = MarkdownTextView.makeSegments(blocks: blocks, prose: .chat, carriesControls: { $0.id == controlled?.id })
        #expect(split.map(Self.kind).filter { $0 != "blank" } == ["prose", "text", "prose"])
    }

    @Test("A copy writes plain text, with list markers as they are typed")
    func copyWritesPlainText() throws {
        let blocks = MarkdownTextView.parse(answer)
        let segments = MarkdownTextView.makeSegments(blocks: blocks, prose: .chat, carriesControls: { _ in false })
        let prose = try #require(Self.prose(segments.first))

        let copied = MarkdownProseComposer.plainText(of: prose)

        #expect(copied == """
        Result
        Children are abundant as outpatients, see the doc.
        What changed downstream:
        - The draft is now v3.
        - The memory is corrected.
        """)
    }

    @Test("Inline markdown keeps its meaning in the text view")
    func inlineStylesCarryOver() throws {
        let blocks = MarkdownTextView.parse(answer)
        let segments = MarkdownTextView.makeSegments(blocks: blocks, prose: .chat, carriesControls: { _ in false })
        let prose = try #require(Self.prose(segments.first))
        let text = prose.string as NSString

        let bold = prose.attribute(.font, at: text.range(of: "abundant").location, effectiveRange: nil) as? NSFont
        #expect(bold?.fontDescriptor.symbolicTraits.contains(.bold) == true)
        let link = prose.attribute(.link, at: text.range(of: "the doc").location, effectiveRange: nil) as? URL
        #expect(link?.host == "example.test")
        let code = prose.attribute(.font, at: text.range(of: "v3").location, effectiveRange: nil) as? NSFont
        #expect(code?.fontDescriptor.symbolicTraits.contains(.monoSpace) == true)
    }

    @Test("The selectable text takes the room the same blocks took one by one")
    func selectableTextMeasuresLikeTheBlocks() {
        StanfordFontRegistrar.registerBundledFonts()
        let source = answer + "\n\n" + String(repeating: "A longer paragraph that wraps across several lines of the column. ", count: 6)

        let selectable = Self.fittingHeight(MarkdownTextView(text: source, isSelectable: true))
        let plain = Self.fittingHeight(MarkdownTextView(text: source, isSelectable: false))

        // With the bundled faces the two agree to the point. The system face a
        // machine without them falls back to is set a point apart per line at
        // some sizes, so the bound is per line, not exact.
        #expect(abs(selectable - plain) <= 16, "selectable \(selectable), block by block \(plain)")
    }

    @Test("One text view holds the whole run and reports the size SwiftUI gives it")
    func oneTextViewHoldsTheRun() throws {
        let host = NSHostingView(rootView: MarkdownTextView(text: "First paragraph.\n\nSecond paragraph.\n\n- An item").frame(width: 480))
        host.frame = NSRect(x: 0, y: 0, width: 480, height: 400)
        host.layoutSubtreeIfNeeded()

        let views = Self.proseViews(in: host)
        #expect(views.count == 1)
        let view = try #require(views.first)
        #expect(view.string.contains("First paragraph."))
        #expect(view.string.contains("An item"))
        #expect(view.frame.height > 0)
        #expect(!view.isEditable)
        #expect(!view.canBecomeKeyView, "Tab passes over the text")
        #expect(
            view.selectedTextAttributes[.backgroundColor] as? NSColor == Stanford.textSelectionNSColor,
            "a selection has the app's colour, as in its other text surfaces"
        )

        view.setSelectedRange(NSRange(location: 0, length: (view.string as NSString).length))
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("astra.tests.prose.\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        #expect(view.writeSelection(to: pasteboard, type: .string))
        #expect(pasteboard.string(forType: .string) == "First paragraph.\nSecond paragraph.\n- An item")
    }

    @Test("A table copies as rows of tab-separated plain cells")
    func tableCopiesAsTabSeparatedText() {
        let rows = [["Site", "**Visits**"], ["`A`", "1,204"]]
        #expect(MarkdownTextView.tabSeparatedText(rows: rows) == "Site\tVisits\nA\t1,204")
    }

    @Test("A copy replaces what the pasteboard held")
    func copyReplacesThePasteboard() {
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("astra.tests.copy.\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        ChatCopyButton.write("first", to: pasteboard)
        ChatCopyButton.write("the answer", to: pasteboard)
        #expect(pasteboard.string(forType: .string) == "the answer")
    }

    // MARK: - Helpers

    private static func kind(_ segment: MarkdownTextView.RenderSegment) -> String {
        switch segment.content {
        case .prose: return "prose"
        case .block(let block):
            switch block.kind {
            case .text: return "text"
            case .codeBlock: return "codeBlock"
            case .table: return "table"
            case .divider: return "divider"
            case .heading: return "heading"
            case .listItem: return "listItem"
            case .blockquote: return "blockquote"
            case .notice: return "notice"
            case .label: return "label"
            case .blank: return "blank"
            }
        }
    }

    private static func prose(_ segment: MarkdownTextView.RenderSegment?) -> NSAttributedString? {
        if case .prose(let prose)? = segment?.content { return prose }
        return nil
    }

    private static func fittingHeight(_ view: MarkdownTextView) -> CGFloat {
        let host = NSHostingView(rootView: view.frame(width: 520))
        host.layoutSubtreeIfNeeded()
        return host.fittingSize.height
    }

    private static func proseViews(in view: NSView) -> [MarkdownProseTextView] {
        (view as? MarkdownProseTextView).map { [$0] } ?? view.subviews.flatMap(proseViews(in:))
    }
}
