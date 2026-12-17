import SwiftUI

/// What one grey line of the conversation says, closed and open.
struct ChatActivityLineContent: Equatable {
    struct Entry: Identifiable, Equatable {
        let id: String
        /// "Read", "Edited"; nil when the label speaks for itself.
        var verb: String?
        let label: String
        /// A command or a program name, shown in the code face.
        var isCode = false
        var count = 1
        var failed = false
        var url: URL?
        /// A sentence or more, shown whole on as many lines as it needs.
        var wraps = false
    }

    var symbolName = "terminal"
    let summary: String
    var failureSummary: String?
    var reachSummary: String?
    var entries: [Entry] = []
    var omittedCount = 0
    var footnote: String?
    let accessibilityLabel: String
    var isExpandable: Bool { !entries.isEmpty }
}

/// A grey line in the conversation that stands for work done: closed, one row
/// that says what needs saying; open, the list behind it.
///
/// The conversation is for what the user and the agent say. Work is shown as
/// one of these between messages, never as a row per step or a card.
struct ChatActivityLineRow: View {
    let content: ChatActivityLineContent
    let identifier: String
    @State private var isExpanded: Bool

    init(content: ChatActivityLineContent, identifier: String, initiallyExpanded: Bool = false) {
        self.content = content
        self.identifier = identifier
        _isExpanded = State(initialValue: initiallyExpanded)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if content.isExpandable {
                Button {
                    isExpanded.toggle()
                } label: {
                    summaryLine
                }
                .buttonStyle(.plain)
                .accessibilityLabel(content.accessibilityLabel)
                .accessibilityValue(isExpanded ? "Expanded" : "Collapsed")
                .accessibilityHint(isExpanded ? "Hides the list" : "Shows the list")
            } else {
                summaryLine
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel(content.accessibilityLabel)
            }
            if isExpanded {
                details
            }
        }
        .padding(.vertical, 2)
        .frame(maxWidth: Stanford.chatParagraphMaxWidth, alignment: .leading)
        .accessibilityIdentifier(identifier)
    }

    private var summaryLine: some View {
        // `.top`, not `.firstTextBaseline`: see `timelineEventRow` in TaskMainView.
        HStack(alignment: .top, spacing: 7) {
            Image(systemName: content.symbolName)
                .font(Stanford.ui(11, weight: .medium))
                .foregroundStyle(Stanford.coolGrey)
                .frame(width: 14)
                .padding(.top, 2)
            // No line limit: the closed line names every failure, `git` or
            // `gh` command and web host, and none of them may be cut off.
            summaryText
                .font(Stanford.chatMeta(12))
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
            if content.isExpandable {
                Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                    .font(Stanford.ui(9, weight: .semibold))
                    .foregroundStyle(Stanford.coolGrey)
                    .padding(.top, 4)
            }
            Spacer(minLength: 0)
        }
        .contentShape(Rectangle())
    }

    /// One `Text`, so a long line wraps as a sentence and only the failure
    /// takes the error colour.
    private var summaryText: Text {
        let failure = Text(content.failureSummary ?? "").foregroundStyle(Stanford.errorRed)
        let separator = content.failureSummary == nil ? "" : ", "
        let reaches = content.reachSummary.map { " · \($0)" } ?? ""
        return Text("\(Text(content.summary))\(Text(separator))\(failure)\(Text(reaches))")
            .foregroundStyle(Stanford.coolGrey)
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 3) {
            ForEach(content.entries) { entry in
                if entry.wraps {
                    wrappedEntry(entry)
                } else {
                    compactEntry(entry)
                }
            }
            if content.omittedCount > 0 {
                Text("and \(content.omittedCount) more")
                    .foregroundStyle(Stanford.coolGrey)
            }
            if let footnote = content.footnote {
                Text(footnote)
                    .foregroundStyle(Stanford.coolGrey)
                    .padding(.top, 1)
            }
        }
        .font(Stanford.chatMeta(12))
        // Under the summary's text: the icon column plus its spacing.
        .padding(.leading, 21)
        .accessibilityIdentifier("\(identifier)Details")
    }

    private func compactEntry(_ entry: ChatActivityLineContent.Entry) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            if let verb = entry.verb {
                Text(verb)
                    .foregroundStyle(Stanford.coolGrey)
            }
            Text(entry.label)
                .font(entry.isCode ? .system(size: 11, design: .monospaced) : Stanford.chatMeta(12))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .truncationMode(.middle)
            if entry.count > 1 {
                Text("×\(entry.count)")
                    .foregroundStyle(Stanford.coolGrey)
            }
            if entry.failed {
                Text("failed")
                    .foregroundStyle(Stanford.errorRed)
            }
            if let url = entry.url {
                Link(url.host ?? url.absoluteString, destination: url)
                    .foregroundStyle(Stanford.link)
                    .help(url.absoluteString)
            }
        }
    }

    /// One `Text` and no stack: the text is selectable, and a stack aligned
    /// on baselines around a selectable text live-locks the layout engine
    /// (see `timelineEventRow` in TaskMainView).
    private func wrappedEntry(_ entry: ChatActivityLineContent.Entry) -> some View {
        let repeats = entry.count > 1 ? Text("  ×\(entry.count)") : Text("")
        return Text("\(Text(MarkdownTextView.markdownAttributed(entry.label)))\(repeats)")
            .foregroundStyle(Stanford.coolGrey)
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
            .tint(Stanford.link)
    }
}
