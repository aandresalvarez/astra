import Foundation
import ASTRAModels
import ASTRACore

/// How a card of the board, a search result and the header name a task.
enum KanbanTaskCardView {
    static func displayTitle(for title: String) -> String {
        shortenIdentifierTokens(deduplicatedRepeatedTitle(title))
    }

    private static func deduplicatedRepeatedTitle(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count.isMultiple(of: 2), !trimmed.isEmpty else { return trimmed }

        let midpoint = trimmed.index(trimmed.startIndex, offsetBy: trimmed.count / 2)
        let firstHalf = String(trimmed[..<midpoint])
        let secondHalf = String(trimmed[midpoint...])

        guard firstHalf == secondHalf else { return trimmed }
        return firstHalf.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Middle-ellipsize identifier-like tokens (long, contain `. _ - /`) so
    /// the recognizable head and tail of the ID stay visible even when the
    /// title gets line-clipped. Normal prose is left alone (M5 in the review).
    static func shortenIdentifierTokens(
        _ text: String,
        maxTokenLength: Int = 28,
        keepEachSide: Int = 10
    ) -> String {
        Formatters.shortenIdentifierTokens(
            text,
            maxTokenLength: maxTokenLength,
            keepEachSide: keepEachSide
        )
    }

    static func outcomeLabel(for status: TaskStatus) -> String? {
        switch status {
        case .pendingUser:
            return "Needs input"
        case .completed:
            return "Run finished"
        case .failed:
            return "Run failed"
        case .cancelled:
            return "Cancelled"
        case .budgetExceeded:
            return "Budget hit"
        case .draft, .queued, .running:
            return nil
        }
    }
}
