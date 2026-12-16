import AppKit
import Foundation
import Testing
@testable import ASTRA

/// Copying a turn or a conversation, and quoting a selection in the reply.
@Suite("Conversation copy and quote")
@MainActor
struct ConversationErgonomicsTests {
    // MARK: - Quote

    @Test("A selection becomes a Markdown quote, line by line")
    func selectionIsQuotedLineByLine() {
        #expect(ConversationQuote.quoted("  First line.\nSecond line.\n\n- An item\n") == """
        > First line.
        > Second line.
        >
        > - An item
        """)
        #expect(ConversationQuote.quoted(" \n ") == nil)
    }

    @Test("A long selection is cut, with a mark")
    func longSelectionIsCut() throws {
        let quote = try #require(ConversationQuote.quoted(String(repeating: "a", count: ConversationQuote.maximumLength + 50)))
        #expect(quote.hasPrefix("> aaa"))
        #expect(quote.hasSuffix("…"))
        #expect(quote.count == ConversationQuote.maximumLength + 3)
    }

    @Test("The quote goes under what is already written, with a line to reply on")
    func quoteIsAddedToTheDraft() {
        #expect(ConversationQuote.draft(adding: "The count is 12.", to: "") == "> The count is 12.\n\n")
        #expect(ConversationQuote.draft(adding: "The count is 12.", to: "Two things:\n") == "Two things:\n\n> The count is 12.\n\n")
        #expect(ConversationQuote.draft(adding: "  ", to: "Kept") == nil)
        #expect(
            ConversationQuote.draft(adding: "Quoted", to: "    let x = 1\nSee above. \n\n") == "    let x = 1\nSee above.\n\n> Quoted\n\n",
            "the draft keeps its own start; only the space at its end makes way"
        )
        #expect(ConversationQuote.draft(adding: "Quoted", to: " \n ") == "> Quoted\n\n")
    }

    @Test("The conversation knows what is selected, and forgets it when the selection ends")
    func selectionIsTracked() {
        let selection = ConversationSelection()
        var quoted: [String] = []
        selection.onQuote = { quoted.append($0) }
        let view = MarkdownProseTextView.make()
        view.selectionObserver = selection
        view.setProse(NSAttributedString(string: "First paragraph.\nSecond paragraph."))

        #expect(!selection.hasSelection)
        selection.quoteSelection()
        #expect(quoted.isEmpty, "nothing selected, nothing quoted")

        view.setSelectedRange(NSRange(location: 6, length: 21))
        #expect(selection.hasSelection)
        #expect(selection.selectedText == "paragraph.\nSecond par")
        selection.quoteSelection()
        #expect(quoted == ["paragraph.\nSecond par"])

        view.setSelectedRange(NSRange(location: 0, length: 0))
        #expect(!selection.hasSelection)
        #expect(selection.selectedText.isEmpty)
    }

    @Test("Nothing is quoted while the reply cannot be written in")
    func noQuoteWhileTheReplyIsClosed() {
        let selection = ConversationSelection()
        var quoted: [String] = []
        selection.onQuote = { quoted.append($0) }
        let view = MarkdownProseTextView.make()
        view.selectionObserver = selection
        view.setProse(NSAttributedString(string: "Reading the files now."))
        view.setSelectedRange(NSRange(location: 0, length: 7))
        #expect(selection.canQuote)

        // A run is going: the reply is closed to typing.
        selection.isReplyAvailable = false
        #expect(selection.hasSelection, "the text can still be selected and copied")
        #expect(!selection.canQuote)
        selection.quoteSelection()
        #expect(quoted.isEmpty)

        selection.isReplyAvailable = true
        selection.quoteSelection()
        #expect(quoted == ["Reading"])
    }

    @Test("A selection in another text takes over; a text that leaves takes its selection with it")
    func selectionFollowsTheTextThatHoldsIt() {
        let selection = ConversationSelection()
        let first = MarkdownProseTextView.make()
        let second = MarkdownProseTextView.make()
        for (view, text) in [(first, "First answer."), (second, "Second answer.")] {
            view.selectionObserver = selection
            view.setProse(NSAttributedString(string: text))
        }

        first.setSelectedRange(NSRange(location: 0, length: 5))
        second.setSelectedRange(NSRange(location: 0, length: 6))
        #expect(selection.selectedText == "Second")

        // The first text giving up its selection does not end the second's.
        first.setSelectedRange(NSRange(location: 0, length: 0))
        #expect(selection.selectedText == "Second")

        selection.viewRemoved(second)
        #expect(!selection.hasSelection)
    }

    @Test("Replacing an answer's text under a selection keeps the selection known")
    func growingTextKeepsItsSelection() {
        let selection = ConversationSelection()
        let view = MarkdownProseTextView.make()
        view.selectionObserver = selection
        view.setProse(NSAttributedString(string: "The answer so far"))
        view.setSelectedRange(NSRange(location: 4, length: 6))

        view.setProse(NSAttributedString(string: "The answer so far, and more."))

        #expect(selection.hasSelection)
        #expect(view.selectedPlainText == "answer")
    }

    @Test("Text that changes under a selection is what gets quoted")
    func changedTextUnderASelectionIsRefreshed() async {
        let selection = ConversationSelection()
        let view = MarkdownProseTextView.make()
        view.selectionObserver = selection
        view.setProse(NSAttributedString(string: "The *answer so far"))
        view.setSelectedRange(NSRange(location: 4, length: 7))
        #expect(selection.selectedText == "*answer")

        // The closing mark arrives: the same range now holds other characters.
        view.setProse(NSAttributedString(string: "The answer so far"))
        // The observer hears after the layout pass that replaced the text.
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }

        #expect(selection.selectedText == "answer ")
    }

    // MARK: - Copy

    @Test("A turn copies as its messages in order, then its answer")
    func turnCopiesMessagesThenAnswer() {
        let timeline = RunThreadTimeline(segments: [
            .narration(TaskRunProgressMessage(id: UUID(), text: "I'll read the schema first.", timestamp: Date(timeIntervalSince1970: 1))),
            .activity(RunActivityLine(id: "after-1", counts: [.read: 2], failedCount: 0, reaches: [], entries: [], omittedCallCount: 0)),
            .narration(TaskRunProgressMessage(id: UUID(), text: "The table has 12 columns.\n", timestamp: Date(timeIntervalSince1970: 2)))
        ])

        #expect(TaskConversationMarkdown.turn(timeline: timeline, answer: "There are 4,210 patients.") == """
        I'll read the schema first.

        The table has 12 columns.

        There are 4,210 patients.
        """)
        #expect(
            TaskConversationMarkdown.turn(timeline: timeline, answer: "The table has 12 columns.")
                == "I'll read the schema first.\n\nThe table has 12 columns.",
            "a run in progress shows its latest text both ways; it is copied once"
        )
        #expect(TaskConversationMarkdown.turn(timeline: .empty, answer: " Done. ") == "Done.")
        #expect(
            TaskConversationMarkdown.turn(timeline: .empty, answer: "Done.", mayOmitEarlierMessages: true)
                == "_Earlier messages are not included._\n\nDone.",
            "a turn copied on its own says when its first messages may not be loaded"
        )
        #expect(TaskConversationMarkdown.turn(timeline: .empty, answer: " ", mayOmitEarlierMessages: true).isEmpty)
    }

    @Test("A copied message keeps the indentation of its first line")
    func copiedMessageKeepsItsIndentation() {
        #expect(TaskConversationMarkdown.body(of: "\n  \n    let x = 1\nDone.\n\n") == "    let x = 1\nDone.")
        #expect(TaskConversationMarkdown.body(of: " \n\t\n").isEmpty)
        #expect(TaskConversationMarkdown.body(of: "  Done. ") == "Done.", "a stray space is not indentation")
        #expect(TaskConversationMarkdown.body(of: "\tlet x = 1") == "\tlet x = 1")

        let markdown = TaskConversationMarkdown.conversation(
            title: "Snippet",
            entries: [.user("    let x = 1\n\nWhat does this do?")],
            omitsEarlierMessages: false
        )
        #expect(markdown == "# Snippet\n\n**You:**\n\n    let x = 1\n\nWhat does this do?\n")
    }

    @Test("A copy of an older part of a long conversation says what it leaves out on both sides")
    func conversationCopySaysWhatItLeavesOut() {
        let markdown = TaskConversationMarkdown.conversation(
            title: "Long task",
            entries: [.user("And then?")],
            omitsEarlierMessages: true,
            omitsNewerMessages: true
        )
        #expect(markdown == """
        # Long task

        _Earlier messages are not included._

        **You:**

        And then?

        _Newer messages are not included._

        """)
    }

    @Test("Nothing to copy leaves the pasteboard as it was")
    func emptyCopyKeepsThePasteboard() {
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("astra.tests.copy.\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        ChatCopyButton.write("kept", to: pasteboard)
        // A turn still waiting for its first message copies as nothing.
        ChatCopyButton.write(TaskConversationMarkdown.turn(timeline: .empty, answer: ""), to: pasteboard)
        #expect(pasteboard.string(forType: .string) == "kept")
    }

    @Test("A conversation copies as Markdown, each side named")
    func conversationCopiesAsMarkdown() {
        let markdown = TaskConversationMarkdown.conversation(
            title: "Count patients",
            entries: [.user("How many patients?"), .agent("There are **4,210**."), .agent("  "), .user("Thanks")],
            omitsEarlierMessages: true
        )

        #expect(markdown == """
        # Count patients

        _Earlier messages are not included._

        **You:**

        How many patients?

        **Agent:**

        There are **4,210**.

        **You:**

        Thanks

        """)
    }
}
