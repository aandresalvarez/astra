import AppKit

/// The faces, colors and measures of the instructions on the Context page.
/// Colors are dynamic, so light and dark need no new styling.
@MainActor
final class WorkspaceContextTextStyle {
    private static let codeInset: CGFloat = 12
    private static let quoteInset: CGFloat = 16

    private let body = Stanford.nsFont(16)
    private let strong = Stanford.nsFont(16, weight: .semibold)
    private let code = Stanford.nsFont(14, design: .monospaced)
    private let headings = [20, 18, 17, 16].map { Stanford.nsHeading($0) }
    private let quoteParagraph: NSParagraphStyle

    /// What a character looks like before any mark, and what is typed next.
    let base: [NSAttributedString.Key: Any]
    private let codeLine: [NSAttributedString.Key: Any]
    private let tableLine: [NSAttributedString.Key: Any]
    /// A list item's second line starts under its first word. Measuring that
    /// for every item would cost more than the rest of the styling.
    private var listParagraphs: [String: NSParagraphStyle] = [:]

    init() {
        let paragraph = Self.paragraph()
        base = [.font: body, .foregroundColor: NSColor.labelColor, .paragraphStyle: paragraph]
        codeLine = [
            .font: code,
            .foregroundColor: NSColor.labelColor,
            .paragraphStyle: Self.paragraph(indent: Self.codeInset, trailing: Self.codeInset, spacing: 0),
            .workspaceContextBlock: WorkspaceContextLayoutManager.Block.code.rawValue
        ]
        tableLine = [.font: code, .foregroundColor: NSColor.labelColor, .paragraphStyle: paragraph]
        quoteParagraph = Self.paragraph(indent: Self.quoteInset)
    }

    private static func paragraph(
        indent: CGFloat = 0,
        firstIndent: CGFloat? = nil,
        trailing: CGFloat = 0,
        spacing: CGFloat = 3
    ) -> NSParagraphStyle {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = Stanford.chatBodyLineSpacing
        paragraph.paragraphSpacing = spacing
        paragraph.headIndent = indent
        paragraph.firstLineHeadIndent = firstIndent ?? indent
        paragraph.tailIndent = -trailing
        return paragraph
    }

    /// One line, with its line break, in its finished look. Only the line with
    /// the cursor shows its marks. Showing them changes nothing on the line
    /// break: TextKit lays out the whole text again when that one changes.
    func styledLine(
        _ text: String,
        content: NSRange,
        kind: WorkspaceContextMarkdown.LineKind,
        showsMarks: Bool
    ) -> NSMutableAttributedString {
        switch kind {
        case .code:
            return NSMutableAttributedString(string: text, attributes: codeLine)
        case .table:
            return NSMutableAttributedString(string: text, attributes: tableLine)
        case .fence(let marks):
            let line = NSMutableAttributedString(string: text, attributes: codeLine)
            line.addAttribute(.foregroundColor, value: Stanford.textSecondaryNSColor, range: content)
            line.addAttributes(Self.mark(shown: showsMarks), range: marks)
            return line
        case .text:
            let line = NSMutableAttributedString(string: text, attributes: base)
            let words = (text as NSString).substring(with: content)
            for token in WorkspaceContextMarkdown.tokens(in: words) where token.range.length > 0 {
                style(token, in: line, content: content, showsMarks: showsMarks)
            }
            return line
        }
    }

    private static func mark(shown: Bool) -> [NSAttributedString.Key: Any] {
        shown ? [.foregroundColor: Stanford.textTertiaryNSColor] : [.workspaceContextHidden: true]
    }

    private func style(
        _ token: WorkspaceContextMarkdown.Token,
        in line: NSMutableAttributedString,
        content: NSRange,
        showsMarks: Bool
    ) {
        let range = token.range
        let whole = NSRange(location: 0, length: line.length)
        switch token.kind {
        case .headingMarker, .emphasisMarker, .codeSpanMarker, .codeFenceMarker, .linkBracket, .linkURL:
            line.addAttributes(Self.mark(shown: showsMarks), range: range)
        case .heading(let level):
            line.addAttribute(.font, value: headings[min(level, headings.count) - 1], range: whole)
        case .listMarker:
            styleListMarker(range, in: line, showsMarks: showsMarks)
        case .blockquoteMarker:
            line.addAttributes([
                .paragraphStyle: quoteParagraph,
                .foregroundColor: Stanford.textSecondaryNSColor,
                .workspaceContextBlock: WorkspaceContextLayoutManager.Block.quote.rawValue
            ], range: whole)
            line.addAttributes(Self.mark(shown: showsMarks), range: range)
        case .divider:
            line.addAttributes(Self.mark(shown: showsMarks), range: range)
            if !showsMarks {
                line.addAttribute(
                    .workspaceContextBlock, value: WorkspaceContextLayoutManager.Block.divider.rawValue, range: content
                )
            }
        case .codeSpan:
            line.addAttributes([.font: code, .workspaceContextChip: true], range: range)
        case .bold:
            // A bold word in a heading keeps the heading's face.
            if line.attribute(.font, at: range.location, effectiveRange: nil) as? NSFont == body {
                line.addAttribute(.font, value: strong, range: range)
            }
        case .italic:
            // The body face may have no italic.
            line.addAttribute(.obliqueness, value: 0.16, range: range)
        case .strikethrough:
            line.addAttributes([
                .foregroundColor: Stanford.textSecondaryNSColor,
                .strikethroughStyle: NSUnderlineStyle.single.rawValue
            ], range: range)
        case .linkLabel:
            line.addAttribute(.foregroundColor, value: Stanford.interactiveNSColor, range: range)
        case .codeBlockLine:
            break
        }
    }

    private func styleListMarker(_ range: NSRange, in line: NSMutableAttributedString, showsMarks: Bool) {
        let marker = line.mutableString.substring(with: range) as NSString
        let dash = marker.rangeOfCharacter(from: CharacterSet(charactersIn: "-*+"))
        let isBullet = dash.location != NSNotFound
        line.addAttribute(
            .paragraphStyle,
            // The bullet's width with and without the marks, for the reason
            // `styledLine` gives.
            value: listParagraph(for: isBullet ? marker.replacingCharacters(in: dash, with: "\u{2022}") : marker as String),
            range: NSRange(location: 0, length: line.length)
        )
        line.addAttribute(
            .foregroundColor,
            value: showsMarks ? Stanford.textTertiaryNSColor : Stanford.textSecondaryNSColor,
            range: range
        )
        if isBullet, !showsMarks {
            line.addAttribute(
                .workspaceContextBullet, value: true,
                range: NSRange(location: range.location + dash.location, length: dash.length)
            )
        }
    }

    private func listParagraph(for marker: String) -> NSParagraphStyle {
        if let known = listParagraphs[marker] { return known }
        let width = (marker as NSString).size(withAttributes: [.font: body]).width
        let paragraph = Self.paragraph(indent: width, firstIndent: 0)
        listParagraphs[marker] = paragraph
        return paragraph
    }
}
