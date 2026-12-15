import SwiftUI

/// A run's messages and work, in order, above its answer: each message as
/// text, each stretch of work as one grey line.
///
/// Equatable on its inputs so an unchanged run is not laid out again when the
/// task view's body runs.
struct RunThreadTimelineView: View, Equatable {
    let timeline: RunThreadTimeline
    /// A live run's text is not selectable (`TaskAnswerTextSelectionPolicy`).
    let isLive: Bool
    @State private var showsEarlierSegments = false

    /// A long run shows its latest segments; the earlier ones are one click away.
    static let collapsedSegmentLimit = 30

    static func == (lhs: RunThreadTimelineView, rhs: RunThreadTimelineView) -> Bool {
        lhs.isLive == rhs.isLive && lhs.timeline == rhs.timeline
    }

    var body: some View {
        let hiddenCount = showsEarlierSegments ? 0 : max(0, timeline.segments.count - Self.collapsedSegmentLimit)
        VStack(alignment: .leading, spacing: 8) {
            if hiddenCount > 0 {
                Button {
                    showsEarlierSegments = true
                } label: {
                    Text("Show \(hiddenCount) earlier \(hiddenCount == 1 ? "step" : "steps")")
                        .font(Stanford.chatMeta(12))
                        .foregroundStyle(Stanford.coolGrey)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("RunThreadTimelineEarlier")
            }
            ForEach(timeline.segments.dropFirst(hiddenCount)) { segment in
                switch segment {
                case .narration(let message):
                    RunNarrationRow(
                        text: message.text,
                        isSelectable: isLive
                            ? TaskAnswerTextSelectionPolicy.liveAnswerTextIsSelectable
                            : TaskAnswerTextSelectionPolicy.completedAnswerMarkdownIsSelectable
                    )
                case .activity(let line):
                    ChatActivityLineRow(
                        content: RunActivityLinePresentation.content(for: line),
                        identifier: "RunActivityLine"
                    )
                }
            }
        }
        .accessibilityIdentifier("RunThreadTimeline")
    }
}

/// One of the agent's messages on the way, with a copy button that shows
/// while the pointer is over the message. It sits in the bottom corner, over
/// the end of the last line's row, which a paragraph rarely fills.
private struct RunNarrationRow: View {
    let text: String
    let isSelectable: Bool
    @State private var isHovering = false

    var body: some View {
        MarkdownTextView(text: text, maxContentWidth: Stanford.chatParagraphMaxWidth, isSelectable: isSelectable)
            .equatable()
            .frame(maxWidth: .infinity, alignment: .leading)
            .overlay(alignment: .bottomTrailing) {
                ChatCopyButton(text: text, help: "Copy message")
                    .padding(4)
                    .background(Stanford.canvasBackground.opacity(0.92), in: RoundedRectangle(cornerRadius: 6))
                    .opacity(isHovering ? 1 : 0)
                    .allowsHitTesting(isHovering)
            }
            .onHover { isHovering = $0 }
    }
}

enum RunActivityLinePresentation {
    static func content(for line: RunActivityLine) -> ChatActivityLineContent {
        ChatActivityLineContent(
            symbolName: symbolName(for: line),
            summary: line.summary,
            failureSummary: line.failureSummary,
            reachSummary: line.reachSummary,
            entries: line.entries.map { entry in
                ChatActivityLineContent.Entry(
                    id: entry.id.uuidString, verb: verb(for: entry.kind), label: entry.label,
                    isCode: entry.kind == .command || entry.kind == .search, count: entry.count, failed: entry.failed
                )
            } + line.links.map { link in
                ChatActivityLineContent.Entry(id: "link-\(link.id.uuidString)", label: link.names, isCode: true, url: link.url)
            },
            omittedCount: line.omittedCallCount,
            accessibilityLabel: "The agent \(line.title.prefix(1).lowercased() + line.title.dropFirst())"
        )
    }

    /// The icon of the work that changes the most: a command, then an edit.
    static func symbolName(for line: RunActivityLine) -> String {
        if line.counts[.command] != nil { return "terminal" }
        if line.counts[.edit] != nil { return "pencil" }
        if line.counts[.read] != nil || line.counts[.search] != nil || line.counts[.web] != nil { return "magnifyingglass" }
        return "wrench.and.screwdriver"
    }

    static func verb(for kind: RunActivityLine.Kind) -> String? {
        switch kind {
        case .read: "Read"
        case .edit: "Edited"
        case .search: "Searched"
        case .web: "Opened"
        case .command: nil
        case .other: "Used"
        }
    }
}
