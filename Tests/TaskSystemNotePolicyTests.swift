import Testing
import Foundation
import ASTRAModels
@testable import ASTRA
import ASTRACore

@Suite("Task system notes")
@MainActor
struct TaskSystemNotePolicyTests {
    private let preflight = """
    Remote workspace preflight: backup, backup is configured for this workspace. SSH aliases: backup, backup.

    ASTRA will launch copilot_cli with SSH-aware filesystem access when the provider supports it.
    """

    private func snapshot(_ events: [(type: String, payload: String)]) -> TaskThreadSnapshot {
        let task = makeTask(goal: "Original goal")
        task.createdAt = Date(timeIntervalSince1970: 100)
        let rows = events.enumerated().map { index, event in
            makeEvent(task: task, type: event.type, payload: event.payload,
                      timestamp: Date(timeIntervalSince1970: Double(110 + index)))
        }
        return TaskThreadSnapshot(goal: task.goal, createdAt: task.createdAt, events: rows, runs: [])
    }

    private func notes(in snapshot: TaskThreadSnapshot) -> [String] {
        snapshot.conversationItems.compactMap { item in
            if case .systemInfo(let text, _, _) = item { return text }
            return nil
        }
    }

    private func groups(in snapshot: TaskThreadSnapshot) -> [TaskSystemNoteGroup] {
        snapshot.conversationItems.compactMap { item in
            if case .systemNotes(let group) = item { return group }
            return nil
        }
    }

    @Test("A long remote task shows its reservation note once and no passed preflight")
    func longRemoteTaskShowsOneNote() {
        var events: [(type: String, payload: String)] = []
        for turn in 1...10 {
            if turn > 1 { events.append(("user.message", "Follow-up \(turn)")) }
            events.append(("system.info", preflight))
            events.append(("system.info", RuntimeExecutionOwnerNotice.legacyEndedWithReservation))
        }

        let thread = snapshot(events)

        // The goal, nine follow-ups, and the one note that still describes the task.
        #expect(thread.conversationItems.count == 11)
        #expect(notes(in: thread) == [RuntimeExecutionOwnerNotice.endedWithReservation])
        #expect(groups(in: thread).isEmpty)
        guard case .systemInfo? = thread.conversationItems.last else {
            Issue.record("Expected the note after the latest message")
            return
        }
    }

    @Test("Notes from before the latest message fold into one line per stretch")
    func answeredNotesFold() {
        let thread = snapshot([
            ("system.info", "Auto allowed Jira to use its saved credentials for this task."),
            ("system.info", "Continuing the saved task within its remaining limits."),
            ("error", "The provider stopped before it answered."),
            ("system.info", "Memory saved: use Python 3.11."),
            ("user.message", "Try again"),
            ("system.info", "The provider is producing new progress.")
        ])

        let folded = groups(in: thread)
        #expect(folded.map(\.summary) == ["2 system notes", "1 system note"])
        #expect(folded.first?.notes.map(\.text) == [
            "Auto allowed Jira to use its saved credentials for this task.",
            "Continuing the saved task within its remaining limits."
        ])
        // An error is never folded, and a note after the latest message shows in full.
        #expect(thread.conversationItems.contains { if case .systemError = $0 { true } else { false } })
        #expect(notes(in: thread) == ["The provider is producing new progress."])
    }

    @Test("A note said again later is shown where it was said last")
    func repeatedNoteKeepsItsLastPlace() {
        let thread = snapshot([
            ("system.info", "Auto allowed Jira to use its saved credentials for this task."),
            ("system.info", "Memory saved: use Python 3.11."),
            ("user.message", "Next"),
            ("system.info", "Auto allowed Jira to use its saved credentials for this task.")
        ])

        #expect(groups(in: thread).map { $0.notes.map(\.text) } == [["Memory saved: use Python 3.11."]])
        #expect(notes(in: thread) == ["Auto allowed Jira to use its saved credentials for this task."])
    }

    @Test("A thread with no follow-up keeps every note in full")
    func singleTurnKeepsNotes() {
        let thread = snapshot([
            ("system.info", "Auto allowed Jira to use its saved credentials for this task."),
            ("system.info", "Memory saved: use Python 3.11.")
        ])

        #expect(groups(in: thread).isEmpty)
        #expect(notes(in: thread).count == 2)
    }

    @Test("Folded notes still reach a provider as context, and open as whole sentences")
    func foldedNotesKeepTheirText() throws {
        let thread = snapshot([
            ("system.info", "Memory saved: use Python 3.11."),
            ("system.info", "Continuing the saved task within its remaining limits."),
            ("user.message", "Next")
        ])

        let item = try #require(thread.conversationItems.first { if case .systemNotes = $0 { true } else { false } })
        #expect(item.systemContextLine == """
        System: Memory saved: use Python 3.11.

        System: Continuing the saved task within its remaining limits.
        """)
        let group = try #require(groups(in: thread).first)
        let content = TaskSystemNotePolicy.content(for: group)
        #expect(content.summary == "2 system notes")
        #expect(content.isExpandable)
        #expect(content.entries.filter { !$0.wraps }.isEmpty)
        #expect(content.entries.map(\.label) == group.notes.map(\.text))
    }

    @Test("Only a passed check is retired, by its opening words")
    func retiredNotes() {
        #expect(TaskSystemNotePolicy.isRetired(preflight))
        #expect(TaskSystemNotePolicy.isRetired("  remote workspace preflight: x"))
        #expect(!TaskSystemNotePolicy.isRetired("The remote workspace preflight: failed"))
        #expect(TaskSystemNotePolicy.displayText(for: "Anything else") == "Anything else")
    }
}

@Suite("Run footer preparation time")
@MainActor
struct RunFooterPreparationTests {
    private func label(providerStartedAfter seconds: Int) -> String? {
        let task = makeTask(goal: "Synthetic")
        let run = TaskRun(task: task)
        run.startedAt = Date(timeIntervalSince1970: 1_000)
        run.completedAt = Date(timeIntervalSince1970: 1_072)
        run.status = .completed
        let receipt = TaskEvent(task: task, eventType: TaskEventTypes.System.runtimeExecutionOwnership,
                                payload: "{\"state\":\"working\",\"providerProcess\":{\"startedSeconds\":\(1_000 + seconds)}}",
                                run: run)
        receipt.timestamp = Date(timeIntervalSince1970: Double(1_000 + seconds))
        return RuntimeLaunchPresentation.durationLabel(
            run: TaskRunSnapshot(input: .init(run: run)),
            events: [TaskEventSnapshot(event: receipt)],
            now: Date(timeIntervalSince1970: 2_000),
            format: { "\($0)s" }
        )
    }

    @Test("A few seconds of preparation are left out of the footer")
    func briefPreparationIsLeftOut() {
        #expect(label(providerStartedAfter: 2) == "Ran for 70s")
        #expect(label(providerStartedAfter: RuntimeLaunchPresentation.briefPreparationSeconds - 1) == "Ran for 68s")
    }

    @Test("A real wait before the provider started stays in the footer")
    func longPreparationStays() {
        #expect(label(providerStartedAfter: RuntimeLaunchPresentation.briefPreparationSeconds) == "Ran for 67s · preparation 5s")
        #expect(label(providerStartedAfter: 30) == "Ran for 42s · preparation 30s")
    }
}

@Suite("Markdown linkifier and inline code")
struct MarkdownLinkifierInlineCodeTests {
    private let address = "s3://bucket/paqs_fd0000_example/RESULTS_paqs_fd0000_example_bundle.zip"

    @Test("A long address inside inline code stays code")
    func addressInInlineCodeStaysCode() {
        MarkdownLinkifier.clearCacheForTests()
        let attributed = MarkdownLinkifier.markdownAttributed("Uploaded to `\(address)` today.")
        let plain = String(attributed.characters)

        #expect(plain == "Uploaded to \(address) today.")
        #expect(!plain.contains("]("))
        #expect(!plain.contains("%60"))
        let codeRun = attributed.runs.first { $0.inlinePresentationIntent?.contains(.code) == true }
        #expect(codeRun.map { String(attributed[$0.range].characters) } == address)
    }

    @Test("A long address outside code is still shortened to a titled link")
    func addressOutsideCodeIsStillShortened() {
        MarkdownLinkifier.clearCacheForTests()
        let url = "https://example.com/a/very/long/path/that/keeps/going/and/going/report-final.html"
        let attributed = MarkdownLinkifier.markdownAttributed("See \(url) and `short code`.")
        let plain = String(attributed.characters)

        #expect(plain == "See example.com/.../report-final.html and short code.")
        #expect(attributed.runs.contains { $0.link?.absoluteString == url })
    }

    @Test("Inline code spans pair backtick runs of the same length")
    func inlineCodeSpans() {
        #expect(MarkdownLinkifier.inlineCodeSpans(in: "no code") == [])
        #expect(MarkdownLinkifier.inlineCodeSpans(in: "a `b` c") == [NSRange(location: 2, length: 3)])
        #expect(MarkdownLinkifier.inlineCodeSpans(in: "``a ` b`` and `c`") == [
            NSRange(location: 0, length: 9), NSRange(location: 14, length: 3)
        ])
        // An opening run with no partner opens nothing.
        #expect(MarkdownLinkifier.inlineCodeSpans(in: "a ` b `` c") == [])
        // An escaped backtick is a literal one; an escaped backslash escapes nothing.
        #expect(MarkdownLinkifier.inlineCodeSpans(in: #"a \` b `c`"#) == [NSRange(location: 7, length: 3)])
        #expect(MarkdownLinkifier.inlineCodeSpans(in: #"a \\`b` c"#) == [NSRange(location: 4, length: 3)])
        // Inside a span a backslash is literal and does not keep it open.
        #expect(MarkdownLinkifier.inlineCodeSpans(in: #"`a\` b"#) == [NSRange(location: 0, length: 4)])
    }

    @Test("An escaped backtick before inline code does not expose the address in it")
    func escapedBacktickBeforeInlineCode() {
        MarkdownLinkifier.clearCacheForTests()
        let attributed = MarkdownLinkifier.markdownAttributed(#"Use \` with care: `"# + address + "` today.")
        let plain = String(attributed.characters)

        #expect(plain == "Use ` with care: \(address) today.")
        #expect(!plain.contains("]("))
        #expect(!plain.contains("%60"))
    }
}
