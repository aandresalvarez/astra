import Foundation
import Testing
import ASTRACore
import ASTRAModels
@testable import ASTRA

/// A run reads as a conversation: what the agent said, in order, and one line
/// for the work it did between two messages. These pin that order, what the
/// closed line states, and that a command is counted in one place only.
@Suite("Run thread timeline")
struct RunThreadTimelineTests {
    @Test("A finished run's messages keep their order, with the work between them as one line")
    func finishedRunReadsAsMessagesAndLines() throws {
        let task = AgentTask(title: "Compare", goal: "Compare the two PDFs")
        let run = finishedRun(task: task)
        let events = [
            event(task, run, "agent.response", "I'll read both files first.", at: 10),
            event(task, run, "tool.use", "Using tool: view: /work/reports/v1.pdf", at: 11),
            event(task, run, "tool.use", "Using tool: view: /work/reports/v1.pdf", at: 12),
            event(task, run, "tool.use", "Using tool: view: /work/reports/v2.pdf", at: 13),
            event(task, run, "tool.use", "Using tool: bash: pdftotext -layout v1.pdf", at: 14),
            event(task, run, "tool.use", "Using tool: bash: pdftotext -layout v1.pdf", at: 15),
            event(task, run, "agent.response", "Both files are text now. Next I'll write the table.", at: 20),
            event(task, run, "tool.use", "Using tool: edit: /work/reports/table.md", at: 21),
            event(task, run, "tool.result.failed", "old_string not found", at: 22),
            event(task, run, "tool.use", "Using tool: edit: /work/reports/table.md", at: 23),
            event(task, run, "agent.response", "The table is in table.md.", at: 30)
        ]

        let snapshot = TaskThreadSnapshot(goal: task.goal, createdAt: Date(timeIntervalSince1970: 1), events: events, runs: [run])
        let runSnapshot = try #require(snapshot.conversationItems.compactMap(Self.run).first)
        let timeline = snapshot.timeline(for: runSnapshot)

        #expect(snapshot.outputPresentation(for: runSnapshot).displayText == "The table is in table.md.")
        #expect(timeline.segments.map(Self.text) == [
            "I'll read both files first.",
            "Read 2 files, ran 2 commands",
            "Both files are text now. Next I'll write the table.",
            "Edited 1 file, 1 failed"
        ], "the answer is not a step: the bubble shows it after these")
        let first = try #require(Self.line(timeline.segments[1]))
        #expect(first.id == "after-\(events[0].id.uuidString)", "the message before the work names the line")
        #expect(first.entries.map { "\($0.label) ×\($0.count)" } == ["v1.pdf ×2", "v2.pdf ×1", "pdftotext -layout v1.pdf ×2"])
        #expect(first.omittedCallCount == 0)
    }

    @Test("A running run shows every message so far and the work after the last one")
    func runningRunShowsWorkInProgress() throws {
        let task = AgentTask(title: "Compare", goal: "Compare the two PDFs")
        let run = TaskRun(task: task)
        run.status = .running
        run.startedAt = Date(timeIntervalSince1970: 5)
        let events = [
            event(task, run, "agent.response", "I'll read both files first.", at: 10),
            event(task, run, "tool.use", "Using tool: Grep: {\"pattern\":\"total\",\"path\":\"/work\"}", at: 11),
            event(task, run, "tool.use", "Using tool: web_fetch: {\"url\":\"https://example.test/spec\"}", at: 12),
            event(task, run, "tool.use", "Using tool: manage_task: {}", at: 13)
        ]

        let timeline = RunThreadTimeline(
            events: events.map(TaskEventSnapshot.init(event:)),
            progressMessages: [TaskRunProgressMessage(id: events[0].id, text: "I'll read both files first.", timestamp: events[0].timestamp)],
            records: [:]
        )

        #expect(timeline.segments.map(Self.text) == [
            "I'll read both files first.",
            "Searched 1 time, opened 1 web page, used 1 tool"
        ])
        let line = try #require(Self.line(timeline.segments[1]))
        #expect(line.entries.map(\.label) == ["total", "example.test", "manage_task"])
    }

    @Test("A command is counted in its run's line and not again as a row of the thread")
    func commandIsCountedOnce() throws {
        let task = AgentTask(title: "Ship", goal: "Push the fix")
        let run = finishedRun(task: task)
        let events = [
            event(task, run, "tool.use", "Using tool: Bash: pdftotext a.pdf", at: 10),
            try commandEvent(task, run, "pdftotext a.pdf", at: 11),
            event(task, run, "tool.use", "Using tool: Bash: echo done && git push origin fix", at: 12),
            try commandEvent(task, run, "echo done && git push origin fix", at: 13),
            event(task, run, "tool.use", "Using tool: Bash: git push origin main", at: 14),
            try commandEvent(task, run, "git push origin main", output: "To https://github.com/acme/widgets.git", at: 15),
            event(task, run, "agent.response", "Pushed.", at: 20)
        ]

        let snapshot = TaskThreadSnapshot(goal: task.goal, createdAt: Date(timeIntervalSince1970: 1), events: events, runs: [run])
        let items = Array(snapshot.conversationItems.dropFirst())
        #expect(items.count == 2, "the push ASTRA can name keeps its row; the other commands are inside the run")
        guard case .externalAction(let push) = items[0] else {
            Issue.record("a named action is a record row")
            return
        }
        #expect(push.title == "Pushed commits")
        let runSnapshot = try #require(Self.run(items[1]))
        let line = try #require(snapshot.timeline(for: runSnapshot).segments.compactMap(Self.line).first)
        #expect(line.title == "Ran 3 commands · git push", "what a command reached outside the machine is stated on the closed line")
    }

    @Test("A command outside any shown run keeps its line in the thread")
    func commandWithoutRunStaysInThread() throws {
        let task = AgentTask(title: "Compare", goal: "Compare the two PDFs")
        let events = [try commandEvent(task, nil, "pdftotext a.pdf", at: 10), try commandEvent(task, nil, "pdftotext b.pdf", at: 11)]
        let items = TaskThreadSnapshot(goal: task.goal, createdAt: Date(timeIntervalSince1970: 1), events: events, runs: []).conversationItems
        guard case .agentCommands(let activity)? = items.last else {
            Issue.record("commands with no run to belong to stay visible")
            return
        }
        #expect(activity.title == "Ran 2 commands")
    }

    @Test("A provider's bare acknowledgement is not a message and does not split the work")
    func bareAcknowledgementIsLeftOut() throws {
        let task = AgentTask(title: "Compare", goal: "Compare the two PDFs")
        let run = finishedRun(task: task)
        let events = [
            event(task, run, "tool.use", "Using tool: bash: ls", at: 10),
            event(task, run, "agent.response", "success", at: 11),
            event(task, run, "tool.use", "Using tool: bash: pwd", at: 12),
            event(task, run, "agent.response", "Success is near: one file is left.", at: 13)
        ]
        let messages = [events[1], events[3]].map {
            TaskRunProgressMessage(id: $0.id, text: $0.payload, timestamp: $0.timestamp)
        }

        let timeline = RunThreadTimeline(events: events.map(TaskEventSnapshot.init(event:)), progressMessages: messages, records: [:])
        #expect(timeline.segments.map(Self.text) == ["Ran 2 commands", "Success is near: one file is left."])
    }

    @Test("An older run's updates, read from its raw output, follow its work")
    func updatesWithoutEventsFollowTheWork() {
        let task = AgentTask(title: "Compare", goal: "Compare the two PDFs")
        let run = finishedRun(task: task)
        let call = event(task, run, "tool.use", "Using tool: bash: ls", at: 10)
        let update = TaskRunProgressMessage(id: UUID(), text: "Listing the folder.", timestamp: Date(timeIntervalSince1970: 100))

        let timeline = RunThreadTimeline(events: [TaskEventSnapshot(event: call)], progressMessages: [update], records: [:])
        #expect(timeline.segments.map(Self.text) == ["Ran 1 command", "Listing the folder."])
    }

    @Test("The open line names the file or the command, whatever shape the provider gave the arguments")
    func labelsReadEveryProviderShape() {
        let cases: [(payload: String, kind: RunActivityLine.Kind, label: String)] = [
            ("Using tool: view: /work/My Reports/v1.pdf", .read, "v1.pdf"),
            ("Using tool: view_file: {\"AbsolutePath\":\"\\/work\\/My Reports\\/v2.pdf\"}", .read, "v2.pdf"),
            ("Using tool: run_command: {\"CommandLine\":\"ls -la \\\".astra\\/tasks\\\"\"}", .command, "ls -la \".astra/tasks\""),
            ("Using tool: run_command: {\"CommandLine\":\"python3 report.py --all", .command, "python3 report.py --all"),
            ("Using tool: apply_patch: *** Begin Patch\n*** Add File: notes/audit.md\n+text", .edit, "audit.md"),
            ("Using tool: shell: cat <<'EOF'\nline\nEOF", .command, "cat <<'EOF'"),
            ("Using tool: sql: {\"query\":\"select 1\"}", .other, "sql"),
            ("Using tool: Read", .read, "Read")
        ]
        for testCase in cases {
            let call = TaskToolCall(id: UUID(), payload: testCase.payload)
            let kind = RunActivityLine.Kind(toolName: call.toolName)
            #expect(kind == testCase.kind, "\(testCase.payload)")
            #expect(RunActivityLine.label(for: call, kind: kind) == testCase.label, "\(testCase.payload)")
        }
        let long = TaskToolCall(id: UUID(), payload: "Using tool: bash: " + String(repeating: "x", count: 300))
        #expect(RunActivityLine.label(for: long, kind: .command).count == RunActivityLine.maximumLabelLength)
    }

    @Test("A long stretch lists a bounded number of entries and counts the rest")
    func openLineIsBounded() throws {
        let task = AgentTask(title: "Scan", goal: "Scan the folder")
        let run = finishedRun(task: task)
        let events = (0..<40).map { event(task, run, "tool.use", "Using tool: bash: step-\($0)", at: TimeInterval(10 + $0)) }
            + [event(task, run, "tool.use", "Running validation tests...", at: 60)]

        let timeline = RunThreadTimeline(events: events.map(TaskEventSnapshot.init(event:)), progressMessages: [], records: [:])
        let line = try #require(timeline.segments.compactMap(Self.line).first)
        #expect(timeline.segments.count == 1)
        #expect(line.summary == "Ran 40 commands", "ASTRA's own validation step is not the agent's tool")
        #expect(line.entries.count == RunActivityLine.maximumEntries)
        #expect(line.omittedCallCount == 40 - RunActivityLine.maximumEntries)
    }

    @Test("The closed line reads as a sentence to a screen reader")
    func closedLineContent() throws {
        let task = AgentTask(title: "Compare", goal: "Compare the two PDFs")
        let run = finishedRun(task: task)
        let events = [
            event(task, run, "tool.use", "Using tool: view: /work/v1.pdf", at: 10),
            event(task, run, "tool.use", "Using tool: bash: pdftotext v1.pdf", at: 11),
            event(task, run, "tool.result.failed", "exit 1", at: 12)
        ]
        let line = try #require(RunThreadTimeline(events: events.map(TaskEventSnapshot.init(event:)), progressMessages: [], records: [:])
            .segments.compactMap(Self.line).first)
        let content = RunActivityLinePresentation.content(for: line)

        #expect(content.summary == "Read 1 file, ran 1 command")
        #expect(content.failureSummary == "1 failed")
        #expect(content.accessibilityLabel == "The agent read 1 file, ran 1 command, 1 failed")
        #expect(content.symbolName == "terminal")
        #expect(content.entries.map(\.verb) == ["Read", nil])
        #expect(content.isExpandable)
    }

    @Test("A line keeps its identity while a long run drops its first calls from the loaded history")
    func lineIdentitySurvivesHistoryEviction() throws {
        let task = AgentTask(title: "Convert", goal: "Convert every page")
        let run = TaskRun(task: task)
        let calls = (0..<8).map { TaskEventSnapshot(event: event(task, run, "tool.use", "Using tool: bash: pdftotext page\($0).pdf", at: TimeInterval(10 + $0))) }

        let whole = RunThreadTimeline(events: calls, progressMessages: [], records: [:])
        let evicted = RunThreadTimeline(events: Array(calls.dropFirst(3)), progressMessages: [], records: [:])

        #expect(whole.segments.map(Self.text) == ["Ran 8 commands"])
        #expect(evicted.segments.map(Self.text) == ["Ran 5 commands"])
        #expect(whole.segments.map(\.id) == evicted.segments.map(\.id), "the same line, so one the reader opened stays open as the run goes on")
    }

    // MARK: - Fixtures

    private func finishedRun(task: AgentTask) -> TaskRun {
        let run = TaskRun(task: task)
        run.status = .completed
        run.startedAt = Date(timeIntervalSince1970: 5)
        run.completedAt = Date(timeIntervalSince1970: 100)
        run.stopReason = "completed"
        return run
    }

    private func event(_ task: AgentTask, _ run: TaskRun?, _ type: String, _ payload: String, at seconds: TimeInterval) -> TaskEvent {
        let event = TaskEvent(task: task, type: type, payload: payload, run: run)
        event.timestamp = Date(timeIntervalSince1970: seconds)
        return event
    }

    /// The marker an Auto run writes for one shell call, as the recorder builds it.
    private func commandEvent(
        _ task: AgentTask, _ run: TaskRun?, _ command: String, output: String = "", at seconds: TimeInterval
    ) throws -> TaskEvent {
        let marker = try #require(AgentExternalActionObserver.resultMarker(
            evidence: "Using tool: Bash: \(command)", output: output, failed: false
        ))
        let event = TaskEvent.structuredPayloadEvent(
            task: task, type: AgentExternalActionObserver.resultEventType, payload: marker, run: run
        )
        event.timestamp = Date(timeIntervalSince1970: seconds)
        return event
    }

    private static func run(_ item: TaskConversationItem) -> TaskRunSnapshot? {
        if case .agentResponse(let run) = item { return run }
        return nil
    }

    private static func line(_ segment: RunThreadTimeline.Segment) -> RunActivityLine? {
        if case .activity(let line) = segment { return line }
        return nil
    }

    private static func text(_ segment: RunThreadTimeline.Segment) -> String {
        switch segment {
        case .narration(let message): message.text
        case .activity(let line): line.title
        }
    }
}
