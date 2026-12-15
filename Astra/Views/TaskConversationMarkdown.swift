import Foundation

/// A conversation, or one turn of it, as Markdown to paste elsewhere: what
/// was said, in order. The grey lines of work are left out; they count tool
/// calls, and the text is what a reader takes with them.
enum TaskConversationMarkdown {
    enum Entry: Equatable {
        case user(String)
        case agent(String)
    }

    static let earlierMessagesNotice = "_Earlier messages are not included._"

    /// A run as text: its messages in order, then its answer. A turn copied
    /// on its own says so when its first messages may not be loaded; inside a
    /// conversation the conversation says it once.
    static func turn(timeline: RunThreadTimeline, answer: String, mayOmitEarlierMessages: Bool = false) -> String {
        var parts: [String] = mayOmitEarlierMessages ? [earlierMessagesNotice] : []
        parts += timeline.segments.compactMap { segment -> String? in
            guard case .narration(let message) = segment else { return nil }
            let text = message.text.trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? nil : text
        }
        let answer = answer.trimmingCharacters(in: .whitespacesAndNewlines)
        // A run still in progress shows its latest text both ways.
        if !answer.isEmpty, parts.last != answer { parts.append(answer) }
        if mayOmitEarlierMessages, parts.count == 1 { return "" }
        return parts.joined(separator: "\n\n")
    }

    static func conversation(title: String, entries: [Entry], omitsEarlierMessages: Bool) -> String {
        var sections = ["# \(title.trimmingCharacters(in: .whitespacesAndNewlines))"]
        if omitsEarlierMessages { sections.append(earlierMessagesNotice) }
        for entry in entries {
            let (speaker, text): (String, String) = switch entry {
            case .user(let text): ("You", text)
            case .agent(let text): ("Agent", text)
            }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { sections.append("**\(speaker):**\n\n\(trimmed)") }
        }
        return sections.joined(separator: "\n\n") + "\n"
    }
}
