import Foundation
import SwiftData
import Testing
import ASTRAModels
@testable import ASTRA

@Suite("Workspace task picker")
@MainActor
struct WorkspaceTaskPickerTests {
    private typealias Group = WorkspaceTaskPickerGroup

    @Test("Tasks are grouped as the board groups them, and drafts never appear")
    func grouping() {
        let entries = WorkspaceTaskPickerEntry.entries(from: [
            makeTask("Done", .completed, isDone: true),
            makeTask("Draft", .draft),
            makeTask("Failed", .failed),
            makeTask("Finished", .completed),
            makeTask("Over budget", .budgetExceeded),
            makeTask("Question", .pendingUser),
            makeTask("Stopped", .cancelled),
            makeTask("Waiting", .queued),
            makeTask("Working", .running)
        ])
        func titles(_ group: Group) -> Set<String> {
            Set(entries.filter { $0.group == group }.map(\.title))
        }
        #expect(titles(.needsInput) == ["Question"])
        #expect(titles(.running) == ["Working"])
        #expect(titles(.queued) == ["Waiting"])
        #expect(titles(.finished) == ["Failed", "Finished", "Over budget", "Stopped"])
        #expect(titles(.closed) == ["Done"])
        #expect(!entries.contains { $0.title == "Draft" })
    }

    @Test("Groups have a fixed order, the newest task leads, and an empty group is left out")
    func order() {
        let state = makeState([
            makeTask("Old result", .completed, minute: 1),
            makeTask("New result", .failed, minute: 9),
            makeTask("Question", .pendingUser, minute: 2),
            makeTask("Waiting", .queued, minute: 5)
        ])
        #expect(state.sections.map(\.group) == [.needsInput, .queued, .finished])
        #expect(state.sections.map(\.group.title) == ["Needs input", "Queued", "Finished"])
        #expect(state.sections.last?.entries.map(\.title) == ["New result", "Old result"])
    }

    @Test("The last run counts and not the last change; the queue keeps the order in which it runs")
    func orderWithinGroups() {
        let renamed = makeTask("Renamed", .completed, minute: 90)
        renamed.completedAt = Date(timeIntervalSince1970: 60)
        let ran = makeTask("Ran", .completed, minute: 5)
        ran.completedAt = ran.updatedAt
        let next = makeTask("Next", .queued, minute: 1)
        let later = makeTask("Later", .queued, minute: 9)
        (next.queuePosition, later.queuePosition) = (1, 2)
        for task in [renamed, ran, next, later] { task.createdAt = .distantPast }

        let entries = WorkspaceTaskPickerEntry.entries(from: [renamed, later, ran, next])
        #expect(entries.map(\.title) == ["Next", "Later", "Ran", "Renamed"])
        // The row shows the date it is ordered by.
        #expect(entries.last?.lastActivity == renamed.completedAt)
    }

    @Test("A question and a closed task carry no dot")
    func dots() {
        let tasks = [makeTask("Question", .pendingUser), makeTask("Closed", .completed, isDone: true)]
        for task in tasks { task.unreadAt = Date() }
        #expect(WorkspaceTaskPickerEntry.entries(from: tasks).map(\.hasNewResult) == [false, false])
    }

    @Test("A group shows eight tasks, and Finished and Closed show five")
    func limits() {
        let tasks = (0..<12).flatMap { minute in
            [
                makeTask("Item question \(minute)", .pendingUser, minute: minute),
                makeTask("Item working \(minute)", .running, minute: minute),
                makeTask("Item waiting \(minute)", .queued, minute: minute),
                makeTask("Item result \(minute)", .completed, minute: minute),
                makeTask("Item closed \(minute)", .completed, isDone: true, minute: minute)
            ]
        }
        var state = makeState(tasks)
        #expect(state.sections.map(\.entries.count) == [8, 8, 8, 5])
        #expect(state.sections.last?.entries.first?.title == "Item result 11")
        state.setQuery("item")
        #expect(state.sections.map(\.group) == Group.allCases)
        #expect(state.sections.map(\.entries.count) == [8, 8, 8, 5, 5])
    }

    @Test("Closed tasks show only while searching")
    func closedOnlyInSearch() {
        var state = makeState([
            makeTask("Weekly report", .completed),
            makeTask("Monthly report", .completed, isDone: true)
        ])
        #expect(shownTitles(state) == ["Weekly report"])
        state.setQuery("REPORT")
        #expect(shownTitles(state) == ["Weekly report", "Monthly report"])
        state.setQuery("monthly")
        #expect(shownTitles(state) == ["Monthly report"])
        state.setQuery("")
        #expect(shownTitles(state) == ["Weekly report"])
    }

    @Test("The search ignores case, accents and the spaces around the text")
    func searchMatching() {
        var state = makeState([makeTask("Café résumé", .completed), makeTask("Tea list", .completed)])
        state.setQuery("  cafe ")
        #expect(shownTitles(state) == ["Café résumé"])
        #expect(state.searchText == "cafe")
        state.setQuery("   ")
        #expect(shownTitles(state).count == 2)
    }

    @Test("The selection starts on the open task, or on the first one when it is not in the list")
    func initialSelection() {
        let question = makeTask("Question", .pendingUser)
        let open = makeTask("Open", .completed)
        let closed = makeTask("Closed", .completed, isDone: true)
        let tasks = [question, open, closed]
        #expect(makeState(tasks, open: open).selection == .task(open.persistentModelID))
        #expect(makeState(tasks, open: closed).selection == .task(question.persistentModelID))
        #expect(makeState([], open: open).selection == nil)
    }

    @Test("Arrows move through every group to the board row and stop at both ends")
    func movement() {
        let question = makeTask("Question", .pendingUser)
        let working = makeTask("Working", .running)
        let result = makeTask("Result", .completed)
        var state = makeState([result, working, question], open: working)

        state.moveSelection(by: -1)
        #expect(state.selection == .task(question.persistentModelID))
        state.moveSelection(by: -1)
        #expect(state.selection == .task(question.persistentModelID))
        state.moveSelection(by: 1)
        state.moveSelection(by: 1)
        #expect(state.selection == .task(result.persistentModelID))
        state.moveSelection(by: 1)
        #expect(state.selection == .board)
        state.moveSelection(by: 1)
        #expect(state.selection == .board)
    }

    @Test("Typing selects the first match; clearing the text goes back to the open task")
    func selectionFollowsTheSearch() {
        let first = makeTask("Report one", .pendingUser)
        let second = makeTask("Report two", .completed)
        let open = makeTask("Notes", .completed)
        var state = makeState([first, second, open], open: open)

        state.setQuery("two")
        #expect(state.selection == .task(second.persistentModelID))
        state.setQuery("")
        #expect(state.selection == .task(open.persistentModelID))
        state.setQuery("nothing like this")
        #expect(state.sections.isEmpty)
        #expect(state.selection == nil)
        // The board row is still there for who asks for it.
        state.moveSelection(by: 1)
        #expect(state.selection == .board)
    }

    @Test("The same text written again keeps the row the arrows chose")
    func rewrittenTextKeepsTheSelection() {
        let first = makeTask("Report one", .pendingUser)
        let second = makeTask("Report two", .completed)
        var state = makeState([first, second])
        state.setQuery("report")
        state.moveSelection(by: 1)
        #expect(state.selection == .task(second.persistentModelID))
        // What a text field does on Return, before it submits.
        state.setQuery("report")
        #expect(state.selection == .task(second.persistentModelID))
        // A space is not another search.
        state.setQuery("report ")
        #expect(state.selection == .task(second.persistentModelID))
        #expect(state.query == "report ")
    }

    @Test("A row carries what it shows")
    func entryContent() throws {
        let task = makeTask("Weekly report", .completed)
        task.isPinned = true
        task.unreadAt = Date(timeIntervalSince1970: 100)
        let waiting = TaskActivityPresentation(taskID: task.id, kind: .waitingForWorker, request: nil)
        let entry = try #require(WorkspaceTaskPickerEntry.entries(
            from: [task], activities: [task.persistentModelID: waiting]
        ).first)
        #expect(entry.isPinned)
        #expect(entry.hasNewResult)
        #expect(entry.state.title == "Waiting for a worker")
        // The board keeps it in Review until the message runs.
        #expect(entry.group == .finished)
    }

    // MARK: Fixtures

    private func makeTask(
        _ title: String, _ status: TaskStatus, isDone: Bool = false, minute: Int = 0
    ) -> AgentTask {
        let task = AgentTask(title: title, goal: title)
        task.status = status
        task.isDone = isDone
        task.updatedAt = Date(timeIntervalSince1970: TimeInterval(minute * 60))
        return task
    }

    private func makeState(_ tasks: [AgentTask], open: AgentTask? = nil) -> WorkspaceTaskPickerState {
        WorkspaceTaskPickerState(
            entries: WorkspaceTaskPickerEntry.entries(from: tasks), openTaskID: open?.persistentModelID
        )
    }

    private func shownTitles(_ state: WorkspaceTaskPickerState) -> [String] {
        state.sections.flatMap(\.entries).map(\.title)
    }
}
