import SwiftUI

/// The notes ASTRA wrote in a stretch of the conversation the user has since
/// answered, as one grey line.
struct TaskSystemNoteGroup: Equatable, Sendable {
    struct Note: Equatable, Sendable {
        let text: String
        /// More than one: the same note, written several times in a row.
        let count: Int
    }

    let notes: [Note]
    /// Of the first note, so the line keeps its identity when a later pass
    /// folds more notes in behind it.
    let timestamp: Date

    var summary: String { notes.count == 1 ? "1 system note" : "\(notes.count) system notes" }
}

/// Which system notes the conversation shows, and how.
///
/// A note is text ASTRA adds between the user's and the agent's messages.
/// Many services write one, and each reads fine alone; a long task repeats
/// them every turn until they outweigh the answers. The rule is by position,
/// not by wording, so it holds for every note and for the ones not written
/// yet:
///
/// - a note that passed a check and asks for nothing is not shown;
/// - a note said again later is shown where it was said last;
/// - a note from before the user's latest message is history, and folds into
///   one line with the others beside it;
/// - a note after the user's latest message shows in full, as it may be the
///   reason the task is waiting.
///
/// Errors are a different item and are never folded.
enum TaskSystemNotePolicy {
    /// Passed checks older builds wrote into the conversation. They stay in
    /// the store and in the log; the thread no longer shows them.
    private static let retiredPrefixes = ["remote workspace preflight:"]

    static func isRetired(_ payload: String) -> Bool {
        let normalized = payload.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return retiredPrefixes.contains { normalized.hasPrefix($0) }
    }

    /// The current wording of a note an older build stored in a longer form.
    static func displayText(for payload: String) -> String {
        payload == RuntimeExecutionOwnerNotice.legacyEndedWithReservation
            ? RuntimeExecutionOwnerNotice.endedWithReservation
            : payload
    }

    /// Applies the position rules to a thread whose adjacent repeats are
    /// already one item.
    static func applying(to items: [TaskConversationItem]) -> [TaskConversationItem] {
        foldingAnswered(droppingEarlierRepeats(items))
    }

    static func droppingEarlierRepeats(_ items: [TaskConversationItem]) -> [TaskConversationItem] {
        var seenLater: Set<String> = []
        var kept: [TaskConversationItem] = []
        kept.reserveCapacity(items.count)
        for item in items.reversed() {
            if case .systemInfo(let text, _, _) = item, !seenLater.insert(text).inserted { continue }
            kept.append(item)
        }
        return kept.reversed()
    }

    static func foldingAnswered(_ items: [TaskConversationItem]) -> [TaskConversationItem] {
        guard let latestUserMessage = items.indices.last(where: { index in
            switch items[index] {
            case .userMessage, .planUserMessage: true
            default: false
            }
        }) else { return items }

        var output: [TaskConversationItem] = []
        output.reserveCapacity(items.count)
        var pending: [TaskSystemNoteGroup.Note] = []
        var pendingTimestamp: Date?

        func flush() {
            if let timestamp = pendingTimestamp {
                output.append(.systemNotes(TaskSystemNoteGroup(notes: pending, timestamp: timestamp)))
            }
            pending = []
            pendingTimestamp = nil
        }

        for (index, item) in items.enumerated() {
            if index < latestUserMessage, case .systemInfo(let text, let timestamp, let count) = item {
                pending.append(.init(text: text, count: count))
                pendingTimestamp = pendingTimestamp ?? timestamp
                continue
            }
            flush()
            output.append(item)
        }
        flush()
        return output
    }

    static func content(for group: TaskSystemNoteGroup) -> ChatActivityLineContent {
        ChatActivityLineContent(
            symbolName: "info.circle",
            summary: group.summary,
            entries: group.notes.enumerated().map { index, note in
                ChatActivityLineContent.Entry(id: "note-\(index)", label: note.text, count: note.count, wraps: true)
            },
            accessibilityLabel: "\(group.summary) from earlier in this task"
        )
    }
}

/// The folded notes of an answered stretch of the conversation.
struct TaskSystemNoteGroupRow: View {
    let group: TaskSystemNoteGroup
    var initiallyExpanded = false

    var body: some View {
        ChatActivityLineRow(
            content: TaskSystemNotePolicy.content(for: group),
            identifier: "TaskSystemNotes",
            initiallyExpanded: initiallyExpanded
        )
    }
}
