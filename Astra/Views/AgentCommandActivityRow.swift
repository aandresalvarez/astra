import SwiftUI

/// The one line the chat shows for the shell commands an agent ran in a
/// stretch of an Auto run.
///
/// Closed, it states the count, any failure, and any `git` or `gh` command or
/// web host, so nothing that needs attention waits behind a click. Open, it
/// lists the programs by name. It sits in the conversation like
/// `ExternalActionRecordRow`, which a named action (a push, a pull request)
/// still gets to itself.
struct AgentCommandActivityRow: View {
    let activity: AgentCommandActivity
    var initiallyExpanded = false

    var body: some View {
        ChatActivityLineRow(
            content: AgentCommandActivityPresentation.content(for: activity),
            identifier: "AgentCommandActivity",
            initiallyExpanded: initiallyExpanded
        )
    }
}

enum AgentCommandActivityPresentation {
    /// What the "Agent" pill says on a single record row.
    static let provenanceNote = "Run by the agent with its own tools."

    static func content(for activity: AgentCommandActivity) -> ChatActivityLineContent {
        ChatActivityLineContent(
            summary: activity.summary,
            failureSummary: activity.failureSummary,
            reachSummary: activity.reachSummary,
            entries: activity.isExpandable ? activity.entries.map { entry in
                ChatActivityLineContent.Entry(id: entry.id.uuidString, label: entry.names, isCode: true,
                                              count: entry.count, failed: entry.failed, url: entry.url)
            } : [],
            omittedCount: activity.omittedCommandCount,
            footnote: provenanceNote,
            accessibilityLabel: accessibilityLabel(for: activity)
        )
    }

    static func accessibilityLabel(for activity: AgentCommandActivity) -> String {
        var parts = ["The agent \(activity.summary.prefix(1).lowercased() + activity.summary.dropFirst())"]
        if let failure = activity.failureSummary { parts.append(failure) }
        if let reaches = activity.reachSummary { parts.append("including \(reaches)") }
        return parts.joined(separator: ", ")
    }
}
