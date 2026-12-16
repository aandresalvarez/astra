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
    static let newerMessagesNotice = "_Newer messages are not included._"

    /// A run as text: its messages in order, then its answer. A turn copied
    /// on its own says so when its first messages may not be loaded; inside a
    /// conversation the conversation says it once.
    static func turn(timeline: RunThreadTimeline, answer: String, mayOmitEarlierMessages: Bool = false) -> String {
        var parts: [String] = mayOmitEarlierMessages ? [earlierMessagesNotice] : []
        parts += timeline.segments.compactMap { segment -> String? in
            guard case .narration(let message) = segment else { return nil }
            let text = body(of: message.text)
            return text.isEmpty ? nil : text
        }
        let answer = body(of: answer)
        // A run still in progress shows its latest text both ways.
        if !answer.isEmpty, parts.last != answer { parts.append(answer) }
        if mayOmitEarlierMessages, parts.count == 1 { return "" }
        return parts.joined(separator: "\n\n")
    }

    /// The notices say what the copy leaves out: the thread shows a window of
    /// a long history, and the reader may be looking at an older part of it.
    static func conversation(
        title: String,
        entries: [Entry],
        omitsEarlierMessages: Bool,
        omitsNewerMessages: Bool = false
    ) -> String {
        var sections = ["# \(title.trimmingCharacters(in: .whitespacesAndNewlines))"]
        if omitsEarlierMessages { sections.append(earlierMessagesNotice) }
        for entry in entries {
            let (speaker, text): (String, String) = switch entry {
            case .user(let text): ("You", text)
            case .agent(let text): ("Agent", text)
            }
            let body = body(of: text)
            if !body.isEmpty { sections.append("**\(speaker):**\n\n\(body)") }
        }
        if omitsNewerMessages { sections.append(newerMessagesNotice) }
        return sections.joined(separator: "\n\n") + "\n"
    }

    /// A message without the blank lines around it. Its first line keeps an
    /// indentation that means something: four spaces or a tab there make a
    /// code block in Markdown, and fewer spaces make nothing.
    static func body(of text: String) -> String {
        var lines = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        while let first = lines.first, first.allSatisfy(\.isWhitespace) { lines.removeFirst() }
        if let first = lines.first {
            let indentation = first.prefix(while: \.isWhitespace)
            if indentation.count < 4, indentation.allSatisfy({ $0 == " " }) {
                lines[0] = String(first.dropFirst(indentation.count))
            }
        }
        var body = Substring(lines.joined(separator: "\n"))
        while let last = body.last, last.isWhitespace { body.removeLast() }
        return String(body)
    }
}

/// The same copies, read from a task's thread as it is loaded.
extension TaskConversationMarkdown {
    /// A run as it reads in the thread: its messages on the way, then its answer.
    ///
    /// The history window can open in the middle of the earliest run it
    /// shows. Copied on its own while earlier history is not loaded
    /// (`standaloneWithEarlierHistory`), that run says its first messages may
    /// be missing.
    @MainActor
    static func turn(
        for run: TaskRunSnapshot,
        in snapshot: TaskThreadSnapshot,
        standaloneWithEarlierHistory: Bool = false
    ) -> String {
        let output = snapshot.outputPresentation(for: run)
        let answer = output.hasDisplayText
            ? output.displayText
            : (snapshot.protocolState(for: run).completionSummary ?? "")
        var mayOmitEarlierMessages = false
        if standaloneWithEarlierHistory {
            let earliestShownRunID = snapshot.conversationItems.lazy.compactMap { item -> UUID? in
                if case .agentResponse(let shown) = item { return shown.id }
                return nil
            }.first
            mayOmitEarlierMessages = earliestShownRunID == run.id
        }
        return turn(
            timeline: snapshot.timeline(for: run),
            answer: answer,
            mayOmitEarlierMessages: mayOmitEarlierMessages
        )
    }

    /// The loaded conversation as Markdown: what each side said, in order.
    @MainActor
    static func conversation(
        title: String,
        snapshot: TaskThreadSnapshot,
        omitsEarlierMessages: Bool,
        omitsNewerMessages: Bool
    ) -> String {
        let entries: [Entry] = snapshot.conversationItems.compactMap { item in
            switch item {
            case .userMessage(_, let text, _), .planUserMessage(let text, _):
                return .user(text)
            case .planAssistantMessage(let text, _), .recapResult(let text, _):
                // A recap is an answer the thread shows as text; it has no run.
                return .agent(text)
            case .agentResponse(let run):
                return .agent(turn(for: run, in: snapshot))
            case .scheduleResult, .systemInfo, .externalAction, .agentCommands, .systemError:
                return nil
            }
        }
        return conversation(
            title: title,
            entries: entries,
            omitsEarlierMessages: omitsEarlierMessages,
            omitsNewerMessages: omitsNewerMessages
        )
    }
}
