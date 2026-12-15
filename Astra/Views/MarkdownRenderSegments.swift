import AppKit
import SwiftUI

extension MarkdownTextView {
    /// What the view draws in one place: a run of prose blocks set as one
    /// selectable text, or a single block drawn by `markdownBlockView`.
    struct RenderSegment: Identifiable {
        enum Content {
            case prose(NSAttributedString)
            case block(MarkdownBlock)
        }

        let id: String
        let content: Content
        let spacingBefore: CGFloat
        var spacingAfter: CGFloat = 0
    }

    /// A table as rows of tab-separated cells, the form a spreadsheet pastes
    /// into columns. Cells are plain text: no emphasis marks or backticks.
    static func tabSeparatedText(rows: [[String]]) -> String {
        rows.map { row in
            row.map { cell in
                plainCellText(cell)
                    .replacingOccurrences(of: "\t", with: " ")
                    .replacingOccurrences(of: "\n", with: " ")
                    .trimmingCharacters(in: .whitespaces)
            }.joined(separator: "\t")
        }.joined(separator: "\n")
    }

    /// A cell's text without its marks. A long bare address is drawn under a
    /// short label the reader never typed; a copy writes the address itself.
    /// A link the agent labelled (`[report](https://…)`) keeps its label.
    static func plainCellText(_ cell: String) -> String {
        let attributed = markdownAttributed(cell)
        var output = ""
        var linked: (url: URL, shown: String)?
        func flushLink() {
            guard let link = linked else { return }
            let address = link.url.absoluteString
            output += !cell.contains(link.shown) && cell.contains(address) ? address : link.shown
            linked = nil
        }
        for run in attributed.runs {
            let shown = String(attributed[run.range].characters)
            if let url = run.link {
                if linked?.url == url {
                    linked?.shown += shown
                } else {
                    flushLink()
                    linked = (url, shown)
                }
            } else {
                flushLink()
                output += shown
            }
        }
        flushLink()
        return output
    }

    /// The height `markdownBlockView` gives a blank block.
    static let blankBlockHeight: CGFloat = 2

    /// Paragraphs, headings, labels and list items that follow one another
    /// become one prose segment, so a selection can run across them. A table,
    /// a code block, a quote, a notice, a divider, or a block that carries
    /// suggestion controls ends the run and is drawn as before.
    ///
    /// The spacing is the spacing `topSpacing` gives the same blocks drawn one
    /// by one: a segment sits where its blocks sat.
    static func makeSegments(
        blocks: [MarkdownBlock],
        prose: MarkdownProseStyle?,
        carriesControls: (MarkdownBlock) -> Bool
    ) -> [RenderSegment] {
        var segments: [RenderSegment] = []
        var run: [MarkdownProseBlock] = []
        var runSpacingBefore: CGFloat = 0
        // Space the last block of the run keeps under itself.
        var spacingBelow: CGFloat = 0
        // Blank blocks after the run: part of it if prose follows, drawn as
        // blocks if the run ends there.
        var heldBlanks: [Int] = []
        var heldSpacing: CGFloat = 0

        func previous(_ index: Int) -> MarkdownBlock? { index > 0 ? blocks[index - 1] : nil }
        func blockSegment(_ index: Int) -> RenderSegment {
            RenderSegment(
                id: blocks[index].id.uuidString,
                content: .block(blocks[index]),
                spacingBefore: topSpacing(for: blocks[index], previous: previous(index))
            )
        }
        func endRun() {
            if let prose, !run.isEmpty {
                segments.append(RenderSegment(
                    // By position, so a live answer keeps its text view, and a
                    // selection in it, as the answer grows.
                    id: "prose-\(segments.count)",
                    content: .prose(MarkdownProseComposer.attributedString(blocks: run, style: prose)),
                    spacingBefore: runSpacingBefore,
                    spacingAfter: spacingBelow
                ))
            }
            run.removeAll(keepingCapacity: true)
            segments.append(contentsOf: heldBlanks.map(blockSegment))
            heldBlanks.removeAll(keepingCapacity: true)
            heldSpacing = 0
            spacingBelow = 0
        }

        for (index, block) in blocks.enumerated() {
            let spacing = topSpacing(for: block, previous: previous(index))
            if prose != nil, let kind = proseKind(block.kind), !carriesControls(block) {
                let padding = prosePadding(kind)
                let content = markdownAttributed(
                    block.content,
                    whitespaceMode: kind == .text && block.content.contains("\n") ? .preserving : .normalized
                )
                if run.isEmpty {
                    runSpacingBefore = spacing + padding.above
                    run.append(MarkdownProseBlock(kind: kind, content: content, spacingBefore: 0))
                } else {
                    run.append(MarkdownProseBlock(
                        kind: kind,
                        content: content,
                        spacingBefore: spacingBelow + heldSpacing + spacing + padding.above
                    ))
                }
                spacingBelow = padding.below
                heldBlanks.removeAll(keepingCapacity: true)
                heldSpacing = 0
            } else if block.kind == .blank, !run.isEmpty {
                heldBlanks.append(index)
                heldSpacing += spacing + blankBlockHeight
            } else {
                endRun()
                segments.append(blockSegment(index))
            }
        }
        endRun()
        return segments
    }

    private static func proseKind(_ kind: BlockKind) -> MarkdownProseBlock.Kind? {
        switch kind {
        case .text: .text
        case .heading(let level): .heading(level: level)
        case .label: .label
        case .listItem(let depth, let marker): .listItem(depth: depth, marker: marker)
        case .codeBlock, .table, .divider, .blockquote, .notice, .blank: nil
        }
    }

    /// The padding `markdownBlockView` puts around a block of this kind.
    private static func prosePadding(_ kind: MarkdownProseBlock.Kind) -> (above: CGFloat, below: CGFloat) {
        switch kind {
        case .heading: (0, 2)
        case .listItem: (1, 1)
        case .text, .label: (0, 0)
        }
    }
}

extension MarkdownProseStyle {
    /// The chat's reading faces and colours, at the current interface scale:
    /// the ones `markdownBlockView` sets the same blocks in.
    static var chat: MarkdownProseStyle {
        MarkdownProseStyle(
            body: Stanford.nsFont(Stanford.chatBodyPointSize),
            listMarker: { Stanford.nsFont($0 == 0 ? 15 : 13) },
            label: Stanford.nsFont(12),
            heading: { Stanford.nsHeading($0 == 1 ? 20 : $0 == 2 ? 18 : 16) },
            monospaced: { .monospacedSystemFont(ofSize: $0, weight: .regular) },
            text: Stanford.readingTextNSColor,
            marker: Stanford.listMarkerNSColor,
            link: Stanford.lagunitaNSColor,
            inlineCodeBackground: Stanford.inlineCodeBackgroundNSColor,
            bodyLineSpacing: Stanford.chatBodyLineSpacing,
            compactLineSpacing: Stanford.chatCompactLineSpacing
        )
    }
}
