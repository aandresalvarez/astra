import AppKit
import SwiftUI

/// What is selected in the conversation's running text, so the reader can
/// quote it in the reply.
///
/// One per conversation, handed down through the environment as a stable
/// reference: only the quote button observes it, so a selection changing does
/// not run the task view's body.
@MainActor
final class ConversationSelection: ObservableObject {
    @Published private(set) var hasSelection = false
    /// Kept as text: the view that holds the selection can be gone, or have
    /// given the selection up, by the time the reader clicks.
    private(set) var selectedText = ""
    private weak var source: MarkdownProseTextView?
    /// The texts of this conversation, and the part of a selection that runs
    /// on from the text it began in into others.
    let reach = ConversationSelectionReach()
    /// Puts a quote of the text into the reply. Whoever sets it keeps it
    /// free of anything that holds this object, and clears it when done.
    var onQuote: (@MainActor (String) -> Void)?
    /// False while the reply cannot be written in, as during a run: a quote
    /// put there could be neither continued nor taken back out.
    @Published var isReplyAvailable = true

    var canQuote: Bool { hasSelection && isReplyAvailable && onQuote != nil }

    func selectionChanged(in view: MarkdownProseTextView) {
        let text = view.selectedPlainText
        if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            source = view
            selectedText = text
            if !hasSelection { hasSelection = true }
        } else if source === view || source == nil {
            clear()
        }
    }

    /// The view left the conversation: its selection went with it.
    func viewRemoved(_ view: MarkdownProseTextView) {
        let wasCovered = reach.covers(view)
        reach.remove(view)
        if source === view {
            clear()
        } else if wasCovered, let anchor = reach.anchor {
            // The selection lost one of its parts.
            selectionChanged(in: anchor)
        }
    }

    func quoteSelection() {
        let text = selectedText
        guard isReplyAvailable, !text.isEmpty else { return }
        onQuote?(text)
    }

    private func clear() {
        source = nil
        selectedText = ""
        if hasSelection { hasSelection = false }
    }
}

private struct ConversationSelectionKey: EnvironmentKey {
    static let defaultValue: ConversationSelection? = nil
}

extension EnvironmentValues {
    /// Set by a conversation that can quote its text in a reply.
    var conversationSelection: ConversationSelection? {
        get { self[ConversationSelectionKey.self] }
        set { self[ConversationSelectionKey.self] = newValue }
    }
}

/// A selection as a Markdown quote in the reply's draft.
enum ConversationQuote {
    /// A quote points at a passage; past this it is cut, with a mark.
    static let maximumLength = 4_000

    /// Each line behind "> ", so the agent and the reader see what is quoted.
    static func quoted(_ selection: String) -> String? {
        var text = selection
            .replacingOccurrences(of: "\r\n", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if text.count > maximumLength {
            text = String(text.prefix(maximumLength)).trimmingCharacters(in: .whitespacesAndNewlines) + "…"
        }
        return text
            .components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces).isEmpty ? ">" : "> \($0)" }
            .joined(separator: "\n")
    }

    /// The draft with the quote under what is already written, and a blank
    /// line after it to write the reply on. Nil when there is nothing to quote.
    /// What is written keeps its own start: an indented first line stays
    /// indented. Only the space at its end makes way for the quote.
    static func draft(adding selection: String, to draft: String) -> String? {
        guard let quote = quoted(selection) else { return nil }
        var written = Substring(draft)
        while let last = written.last, last.isWhitespace { written.removeLast() }
        return (written.isEmpty ? "" : written + "\n\n") + quote + "\n\n"
    }
}

/// Shown over the conversation while some of its text is selected.
struct ConversationQuoteChip: View {
    @ObservedObject var selection: ConversationSelection

    var body: some View {
        if selection.hasSelection, selection.isReplyAvailable {
            Button {
                selection.quoteSelection()
            } label: {
                Label("Quote in reply", systemImage: "text.quote")
                    .font(Stanford.ui(12, weight: .medium))
                    .foregroundStyle(Stanford.readingText)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(Stanford.cardBackground, in: Capsule())
                    .overlay(Capsule().stroke(Stanford.borderSubtle, lineWidth: 1))
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .help("Put the selected text in your reply as a quote")
            .accessibilityIdentifier("ConversationQuoteChip")
            .transition(.opacity)
        }
    }
}
