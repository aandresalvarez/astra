import Foundation
import Testing
@testable import ASTRA

/// What the Context page reads from the Markdown source.
@Suite("Workspace context Markdown")
struct WorkspaceContextMarkdownTests {
    private typealias Markdown = WorkspaceContextMarkdown

    private static func kinds(of text: String) -> [Markdown.LineKind] {
        let source = text as NSString
        var fence: Markdown.Fence?
        var kinds: [Markdown.LineKind] = []
        Markdown.forEachLine(of: source, in: NSRange(location: 0, length: source.length)) { _, content in
            let result = Markdown.read(content, of: source, inside: fence)
            fence = result.fence
            kinds.append(result.kind)
        }
        return kinds
    }

    /// What is left of a line when its marks are hidden.
    private static func shownText(of line: String) -> String {
        let shown = NSMutableString(string: line)
        for token in Markdown.tokens(in: line).reversed() where Markdown.isMarker(token.kind) {
            shown.replaceCharacters(in: token.range, with: "")
        }
        return shown as String
    }

    // MARK: Lines

    @Test("Lines between two fences are code, whatever they look like")
    func fencedCode() {
        let kinds = Self.kinds(of: "before\n```swift\n# not a heading\n| not | a table |\n```\nafter\n")
        #expect(kinds == [
            .text,
            .fence(marks: NSRange(location: 7, length: 3)),
            .code,
            .code,
            .fence(marks: NSRange(location: 50, length: 3)),
            .text
        ])
    }

    @Test("Only a run of the same mark, at least as long and with nothing after it, closes a code block", arguments: [
        ("````", "```", false),
        ("```", "````", true),
        ("```", "~~~", false),
        ("~~~", "~~~", true),
        ("```", "```swift", false),
        ("```", "   ```", true),
        ("```", "    ```", false)
    ])
    func closingFence(opening: String, candidate: String, closes: Bool) {
        let kinds = Self.kinds(of: "\(opening)\ncode\n\(candidate)\nafter")
        #expect((kinds.last == .text) == closes)
    }

    @Test("Three backticks that open and close on one line are inline code")
    func inlineTripleBackticks() {
        #expect(Self.kinds(of: "```like this```\nafter") == [.text, .text])
    }

    @Test("A line that starts with a pipe is a table row")
    func tableRow() {
        #expect(Self.kinds(of: "| a | b |\n  | 1 | 2 |\na | b") == [.table, .table, .text])
    }

    // MARK: Marks

    @Test("Marks are found, and text that only looks like a mark is not", arguments: [
        ("## Before **you** start", "Before you start"),
        ("Read the **request** and `reply.md`.", "Read the request and reply.md."),
        ("See [the guide](https://example.org/a_b_c).", "See the guide."),
        ("Write file_name_v2 and other_file_name.", "Write file_name_v2 and other_file_name."),
        ("Use \\*every\\* column.", "Use \\*every\\* column."),
        ("`a_b` and _this_", "a_b and this"),
        ("2 * 3 * 4", "2 * 3 * 4"),
        ("Plain text.", "Plain text.")
    ])
    func hiddenMarks(line: String, shown: String) {
        #expect(Self.shownText(of: line) == shown)
    }

    // MARK: Outline

    @Test("The outline has every heading, without its marks and not those in code")
    func outline() {
        let text = """
        # Deliveries
        Text
        ## Before **you** start
        ```sh
        # a comment in a script
        ```
        ### Code with `marks`
        #no space
        ####### seven
        ##
        """
        let headings = Markdown.headings(in: text as NSString)
        #expect(headings.map(\.title) == ["Deliveries", "Before you start", "Code with marks"])
        #expect(headings.map(\.level) == [1, 2, 3])
        let source = text as NSString
        #expect(headings.map(\.location) == ["# Del", "## Bef", "### Cod"].map { source.range(of: $0).location })
    }

    @Test("Closing a code block brings the headings below it back")
    func outlineAfterFenceChange() {
        let open = "# One\n```\n# Two\n"
        #expect(Markdown.headings(in: open as NSString).map(\.title) == ["One"])
        #expect(Markdown.headings(in: open + "```\n# Three" as NSString).map(\.title) == ["One", "Three"])
    }

    @Test("An outline row is indented by its level, from the highest level in the text")
    @MainActor
    func outlineDepth() {
        let outline = WorkspaceContextOutline(headings: [2, 3, 6, 2].enumerated().map { index, level in
            WorkspaceContextMarkdown.Heading(title: "\(index)", level: level, location: index * 10)
        })
        #expect(outline.items.map { WorkspaceContextOutline.depth(of: $0, in: outline.items) } == [0, 1, 3, 0])
    }

    @Test("A character belongs to the last heading above it")
    @MainActor
    func outlinePlace() {
        let outline = WorkspaceContextOutline(headings: [
            .init(title: "One", level: 1, location: 5), .init(title: "Two", level: 1, location: 20)
        ])
        #expect([0, 5, 19, 20, 900].map(outline.place(at:)) == [
            .instructions, .heading(0), .heading(0), .heading(1), .heading(1)
        ])
    }
}
