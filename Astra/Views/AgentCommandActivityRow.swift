import SwiftUI

/// The one line the chat shows for the shell commands an agent ran in a
/// stretch of an Auto run.
///
/// Closed, it states the count, any failure, and any `git` or `gh` command or
/// web host, so nothing that needs attention waits behind a click. Open, it
/// lists the programs by name.
/// It sits in the conversation like `ExternalActionRecordRow`, which a named
/// action (a push, a pull request) still gets to itself.
struct AgentCommandActivityRow: View {
    let activity: AgentCommandActivity
    @State private var isExpanded: Bool

    init(activity: AgentCommandActivity, initiallyExpanded: Bool = false) {
        self.activity = activity
        _isExpanded = State(initialValue: initiallyExpanded)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if activity.isExpandable {
                Button {
                    isExpanded.toggle()
                } label: {
                    summaryLine
                }
                .buttonStyle(.plain)
                .accessibilityLabel(AgentCommandActivityPresentation.accessibilityLabel(for: activity))
                .accessibilityValue(isExpanded ? "Expanded" : "Collapsed")
                .accessibilityHint(isExpanded ? "Hides the commands" : "Shows the commands")
            } else {
                summaryLine
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel(AgentCommandActivityPresentation.accessibilityLabel(for: activity))
            }
            if isExpanded {
                details
            }
        }
        .padding(.vertical, 2)
        .frame(maxWidth: Stanford.chatParagraphMaxWidth, alignment: .leading)
        .accessibilityIdentifier("AgentCommandActivity")
    }

    private var summaryLine: some View {
        // `.top`, not `.firstTextBaseline`: see `timelineEventRow` in TaskMainView.
        HStack(alignment: .top, spacing: 7) {
            Image(systemName: "terminal")
                .font(Stanford.ui(11, weight: .medium))
                .foregroundStyle(Stanford.coolGrey)
                .frame(width: 14)
                .padding(.top, 2)
            summaryText
                .font(Stanford.chatMeta(12))
                .lineLimit(2)
                .multilineTextAlignment(.leading)
            if activity.isExpandable {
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
        let failure = Text(activity.failureSummary ?? "").foregroundStyle(Stanford.errorRed)
        let separator = activity.failureSummary == nil ? "" : ", "
        let reaches = activity.reachSummary.map { " · \($0)" } ?? ""
        return Text("\(Text(activity.summary))\(Text(separator))\(failure)\(Text(reaches))")
            .foregroundStyle(Stanford.coolGrey)
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 3) {
            ForEach(activity.entries) { entry in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(entry.names)
                        .font(.system(size: 11, design: .monospaced))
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
            if activity.omittedCommandCount > 0 {
                Text("and \(activity.omittedCommandCount) more")
                    .foregroundStyle(Stanford.coolGrey)
            }
            Text(AgentCommandActivityPresentation.provenanceNote)
                .foregroundStyle(Stanford.coolGrey)
                .padding(.top, 1)
        }
        .font(Stanford.chatMeta(12))
        // Under the summary's text: the icon column plus its spacing.
        .padding(.leading, 21)
        .accessibilityIdentifier("AgentCommandActivityDetails")
    }
}

enum AgentCommandActivityPresentation {
    /// What the "Agent" pill says on a single record row.
    static let provenanceNote = "Run by the agent with its own tools."

    static func accessibilityLabel(for activity: AgentCommandActivity) -> String {
        var parts = ["The agent \(activity.summary.prefix(1).lowercased() + activity.summary.dropFirst())"]
        if let failure = activity.failureSummary { parts.append(failure) }
        if let reaches = activity.reachSummary { parts.append("including \(reaches)") }
        return parts.joined(separator: ", ")
    }
}
