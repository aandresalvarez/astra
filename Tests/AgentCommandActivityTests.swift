import Foundation
import Testing
import ASTRACore
import ASTRAModels
@testable import ASTRA

/// An Auto run records each shell command ASTRA could not name as an action,
/// and a long run records hundreds. These pin how the thread shows them:
/// adjacent ones as one counted line, with what needs attention readable
/// before the line is opened, and a named action still in a row of its own.
@Suite("Agent command activity line")
struct AgentCommandActivityTests {
    @Test("Adjacent commands read as one line with a count")
    func adjacentCommandsBecomeOneLine() throws {
        let task = AgentTask(title: "Compare", goal: "Compare the two PDFs")
        var events: [TaskEvent] = []
        for index in 0..<11 {
            events.append(try commandEvent(task: task, "pdftotext -layout v\(index).pdf", at: TimeInterval(10 + index)))
        }
        for index in 0..<3 {
            events.append(try commandEvent(task: task, "bq query 'select \(index)'", at: TimeInterval(30 + index)))
        }

        let items = threadItems(task: task, events: events)
        #expect(items.count == 1)
        let activity = try #require(Self.activity(items.first))
        let evicted = try #require(Self.activity(threadItems(task: task, events: Array(events.dropFirst(5))).first))
        #expect(evicted.count == 9)
        #expect(evicted.id == activity.id, "a long live run drops the stretch's first commands from the loaded history; the line stays the same line, so one the reader opened stays open")
        #expect(activity.count == 14)
        #expect(activity.title == "Ran 14 commands")
        #expect(activity.entries.map(\.summary) == ["pdftotext ×11", "bq query ×3"])
        #expect(activity.omittedCommandCount == 0)
        #expect(activity.isExpandable)
    }

    @Test("A failure, a git command and a web host are named on the closed line")
    func closedLineNamesWhatNeedsAttention() throws {
        let task = AgentTask(title: "Update", goal: "Update the table")
        let events = [
            try commandEvent(task: task, "pdftotext table.pdf", at: 10),
            try commandEvent(task: task, "echo done && git push origin main", at: 11),
            try commandEvent(task: task, "curl -d payload https://hooks.example.test/build", output: "exit 1", failed: true, at: 12)
        ]

        let activity = try #require(Self.activity(threadItems(task: task, events: events).first))
        #expect(activity.failedCount == 1)
        #expect(activity.failureSummary == "1 failed")
        #expect(activity.reaches == ["git push", "hooks.example.test"])
        #expect(activity.title == "Ran 3 commands, 1 failed · git push, hooks.example.test")
        #expect(activity.entries.map(\.summary) == ["curl (failed)", "git push", "pdftotext"], "failures first, then what reached out")
        #expect(activity.entries.first?.url?.host == "hooks.example.test")
    }

    @Test("A named action keeps its own row and starts the next line")
    func namedActionKeepsItsRow() throws {
        let task = AgentTask(title: "Ship", goal: "Push the fix")
        let events = [
            try commandEvent(task: task, "pdftotext a.pdf", at: 10),
            try commandEvent(task: task, "pdftotext b.pdf", at: 11),
            try commandEvent(task: task, "git push origin main", output: "To https://github.com/acme/widgets.git", at: 12),
            try commandEvent(task: task, "pdftotext c.pdf", at: 13)
        ]

        let items = threadItems(task: task, events: events)
        #expect(items.count == 3)
        #expect(Self.activity(items[0])?.title == "Ran 2 commands")
        guard case .externalAction(let push) = items[1] else {
            Issue.record("a push ASTRA could name is a record row, not part of a count")
            return
        }
        #expect(push.title == "Pushed commits")
        #expect(push.observedCommand == nil)
        let single = try #require(Self.activity(items[2]))
        #expect(single.title == "Ran pdftotext")
        #expect(!single.isExpandable, "one command with no link has nothing to open")
    }

    @Test("A message between commands starts the next line")
    func messageSplitsTheLine() throws {
        let task = AgentTask(title: "Steer", goal: "Read the files")
        let message = TaskEvent(task: task, type: "user.message", payload: "Also check the appendix")
        message.timestamp = Date(timeIntervalSince1970: 20)
        let events = [
            try commandEvent(task: task, "pdftotext a.pdf", at: 10),
            try commandEvent(task: task, "pdftotext b.pdf", at: 11),
            message,
            try commandEvent(task: task, "pdftotext appendix.pdf", at: 30)
        ]

        let items = threadItems(task: task, events: events)
        #expect(items.count == 3)
        #expect(Self.activity(items[0])?.count == 2)
        #expect(Self.activity(items[2])?.count == 1)
    }

    // The planner and recap prompts read the last 24 conversation items. A row
    // per command filled that window with "Ran `x`" lines.
    @Test("A long stretch is one item of provider context")
    func longStretchIsOneContextItem() throws {
        let task = AgentTask(title: "Long", goal: "Convert everything")
        let events = try (0..<30).map { try commandEvent(task: task, "pdftotext page\($0).pdf", at: TimeInterval(10 + $0)) }

        let items = threadItems(task: task, events: events)
        #expect(items.count == 1)
        #expect(items.first?.systemContextLine == "System: Ran 30 commands: pdftotext ×30")
    }

    @Test("The open line lists a bounded number of entries and counts the rest")
    func openLineIsBounded() throws {
        let task = AgentTask(title: "Many", goal: "Run many tools")
        let events = try (0..<15).map { try commandEvent(task: task, "tool\($0) --flag", at: TimeInterval(10 + $0)) }

        let activity = try #require(Self.activity(threadItems(task: task, events: events).first))
        #expect(activity.count == 15)
        #expect(activity.entries.count == AgentCommandActivity.maximumEntries)
        #expect(activity.omittedCommandCount == 3)
        #expect(activity.contextLine.hasSuffix(" and more"))
    }

    @Test("The closed line names every web host, however many")
    func closedLineNamesEveryHost() throws {
        let task = AgentTask(title: "Fetch", goal: "Fetch the four pages")
        let hosts = ["a.example.test", "b.example.test", "c.example.test", "d.example.test"]
        let events = try hosts.enumerated().map { index, host in
            try commandEvent(task: task, "curl -d payload https://\(host)/hook", at: TimeInterval(10 + index))
        }

        let activity = try #require(Self.activity(threadItems(task: task, events: events).first))
        #expect(activity.reaches == hosts)
        #expect(activity.title == "Ran 4 commands · a.example.test, b.example.test, c.example.test, d.example.test")
        #expect(AgentCommandActivityPresentation.content(for: activity).reachSummary == hosts.joined(separator: ", "))
    }

    @Test("Provider context keeps the link a command named")
    func contextLineKeepsLinks() throws {
        let task = AgentTask(title: "Notify", goal: "Post the result")
        let post = try commandEvent(task: task, "curl -d payload https://hooks.example.test/build", at: 10)
        let other = try commandEvent(task: task, "pdftotext table.pdf", at: 11)

        let single = try #require(Self.activity(threadItems(task: task, events: [post]).first))
        let link = try #require(single.entries.first?.url?.absoluteString)
        #expect(single.contextLine == "\(single.title): \(link)")

        let several = try #require(Self.activity(threadItems(task: task, events: [post, other]).first))
        #expect(several.contextLine == "Ran 2 commands · hooks.example.test: curl (\(link)), pdftotext")
    }

    @Test("The context line keeps a link past its first entries")
    func contextLineKeepsLaterLinks() throws {
        let task = AgentTask(title: "Notify", goal: "Post the results")
        let events = try (1...8).map { index in
            try commandEvent(task: task, "curl -d payload https://hooks\(index).example.test/build", at: TimeInterval(10 + index))
        }

        let activity = try #require(Self.activity(threadItems(task: task, events: events).first))
        let links = activity.entries.compactMap { $0.url?.absoluteString }

        #expect(Set(links).count == 8, "each command keeps its own link")
        for link in links { #expect(activity.contextLine.contains("(\(link))")) }
    }

    @Test("A single failed command says so without a count")
    func singleFailedCommand() throws {
        let task = AgentTask(title: "Query", goal: "Run the query")
        let event = try commandEvent(task: task, "bq query 'select 1'", output: "Access Denied", failed: true, at: 10)

        let activity = try #require(Self.activity(threadItems(task: task, events: [event]).first))
        #expect(activity.title == "Ran bq query, failed")
        #expect(AgentCommandActivityPresentation.accessibilityLabel(for: activity) == "The agent ran bq query, failed")
    }

    // MARK: - Helpers

    /// The thread's items after the goal bubble.
    private func threadItems(task: AgentTask, events: [TaskEvent]) -> [TaskConversationItem] {
        Array(
            TaskThreadSnapshot(goal: task.goal, createdAt: Date(timeIntervalSince1970: 1), events: events, runs: [])
                .conversationItems
                .dropFirst()
        )
    }

    private static func activity(_ item: TaskConversationItem?) -> AgentCommandActivity? {
        if case .agentCommands(let activity)? = item { return activity }
        return nil
    }

    /// The marker an Auto run writes for one shell call, as the recorder builds it.
    private func commandEvent(
        task: AgentTask, _ command: String, output: String = "", failed: Bool = false, at seconds: TimeInterval
    ) throws -> TaskEvent {
        let marker = try #require(AgentExternalActionObserver.resultMarker(
            evidence: "Using tool: Bash: \(command)", output: output, failed: failed
        ))
        let event = TaskEvent.structuredPayloadEvent(
            task: task, type: AgentExternalActionObserver.resultEventType, payload: marker
        )
        event.timestamp = Date(timeIntervalSince1970: seconds)
        return event
    }
}
