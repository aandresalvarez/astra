import Foundation

/// A conversation, or one turn of it, as Markdown to paste elsewhere: what
/// was said, in order. The grey lines of work are left out; they count tool
/// calls, and the text is what a reader takes with them.
enum TaskConversationMarkdown {
    enum Entry: Equatable {
        case user(String)
        case agent(String)
    }

    /// A run as text: its messages in order, then its answer.
    static func turn(timeline: RunThreadTimeline, answer: String) -> String {
        var parts: [String] = timeline.segments.compactMap { segment in
            guard case .narration(let message) = segment else { return nil }
            let text = message.text.trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? nil : text
        }
        let answer = answer.trimmingCharacters(in: .whitespacesAndNewlines)
        // A run still in progress shows its latest text both ways.
        if !answer.isEmpty, parts.last != answer { parts.append(answer) }
        return parts.joined(separator: "\n\n")
    }

    static func conversation(title: String, entries: [Entry], omitsEarlierMessages: Bool) -> String {
        var sections = ["# \(title.trimmingCharacters(in: .whitespacesAndNewlines))"]
        if omitsEarlierMessages { sections.append("_Earlier messages are not included._") }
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
