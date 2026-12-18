import AppKit
import SwiftUI

/// The text of the blocks that are drawn one by one — a code block, a table
/// cell, a paragraph or list item with controls under it — set for the same
/// text view the running prose uses. With every text of an
/// answer in such a view, a selection that begins in one can run on through
/// the others (`ConversationSelectionReach`).
extension MarkdownTextView {
    /// A table with more cells than this keeps plain texts.
    static let selectableTableCellLimit = 300

    struct BlockProseKey: Hashable {
        let block: UUID
        /// A cell's place in its table; a code block has none.
        var row = -1
        var column = -1
    }

    /// What the cells of one table share.
    struct TableCellTexts {
        let table: UUID
        let copyOffers: [MarkdownProseCopyOffer]
    }

    /// The faces `tableCellView` sets a cell in.
    enum TableCellFace {
        case header
        case body
        case numeric
        /// A status word, in its colour, on one line.
        case status(Color)
    }

    /// A paragraph or a list item that is drawn on its own because it carries
    /// suggestion controls, set as it would be within a run of prose.
    static func blockProse(_ content: String, kind: MarkdownProseBlock.Kind) -> NSAttributedString {
        let preservesBreaks = kind == .text && content.contains("\n")
        return MarkdownProseComposer.attributedString(
            blocks: [MarkdownProseBlock(
                kind: kind,
                content: markdownAttributed(content, whitespaceMode: preservesBreaks ? .preserving : .normalized),
                spacingBefore: 0
            )],
            style: .chat
        )
    }

    static func codeProse(_ code: String) -> NSAttributedString {
        MarkdownProseComposer.text(
            AttributedString(code),
            font: Stanford.nsFont(12, design: .monospaced),
            lineSpacing: 3,
            style: .chat
        )
    }

    static func cellProse(_ cell: String, face: TableCellFace, alignment: NSTextAlignment) -> NSAttributedString {
        switch face {
        case .header:
            MarkdownProseComposer.text(markdownAttributed(cell), font: Stanford.nsFont(13), alignment: alignment, style: .chat)
        case .body:
            MarkdownProseComposer.text(markdownAttributed(cell), font: Stanford.nsFont(14), alignment: alignment, style: .chat)
        case .numeric:
            MarkdownProseComposer.text(
                AttributedString(cell),
                font: Stanford.nsFont(13, design: .monospaced),
                alignment: alignment,
                style: .chat
            )
        case .status(let color):
            // The pill hugs its word; the cell's frame places the pill.
            MarkdownProseComposer.text(
                AttributedString(cell),
                font: Stanford.nsFont(11, weight: .semibold),
                color: NSColor(color),
                isOneLine: true,
                style: .chat
            )
        }
    }
}
