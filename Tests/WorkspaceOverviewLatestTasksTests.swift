import Foundation
import SwiftData
import Testing
import ASTRACore
import ASTRAModels
@testable import ASTRA

@Suite("Workspace overview latest tasks")
@MainActor
struct WorkspaceOverviewLatestTasksTests {
    private let container: ModelContainer
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    init() throws {
        container = try ModelContainer(
            for: ASTRASchema.current,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        container.mainContext.autosaveEnabled = false
    }

    private func task(
        _ title: String, _ status: TaskStatus, hoursAgo: Double,
        isDone: Bool = false, isUnread: Bool = false, conversation: String = ""
    ) -> AgentTask {
        let task = AgentTask(title: title, goal: title)
        container.mainContext.insert(task)
        task.status = status
        task.isDone = isDone
        task.unreadAt = isUnread ? now : nil
        task.draftMessages = conversation
        task.updatedAt = now.addingTimeInterval(-hoursAgo * 3_600)
        return task
    }

    @Test("The four most recent, those that wait for the person first")
    func picksAndOrders() {
        let latest = WorkspaceOverviewLatestTasks(tasks: [
            task("old answer", .pendingUser, hoursAgo: 200),
            task("finished", .completed, hoursAgo: 3),
            task("running", .running, hoursAgo: 1),
            task("oldest", .completed, hoursAgo: 500),
            task("new answer", .pendingUser, hoursAgo: 2),
            task("queued", .queued, hoursAgo: 4)
        ])
        #expect(latest.rows.map(\.title) == ["new answer", "old answer", "running", "finished"])
        #expect(latest.total == 6)
        #expect(latest.seeAllTitle == "See all 6")
    }

    @Test("The last run counts, not the last change")
    func ordersByActivity() {
        let renamed = task("renamed", .completed, hoursAgo: 0)
        renamed.createdAt = .distantPast
        renamed.completedAt = now.addingTimeInterval(-40 * 3_600)
        let latest = WorkspaceOverviewLatestTasks(tasks: [renamed, task("finished", .completed, hoursAgo: 3)])
        #expect(latest.rows.map(\.title) == ["finished", "renamed"])
    }

    private static let conversation = #"[{"role":"user","content":"Plan the refresh"}]"#

    @Test("A saved conversation is listed as a draft, by date, and does not count for the board")
    func savedConversationsAreListed() throws {
        let latest = WorkspaceOverviewLatestTasks(tasks: [
            task("finished", .completed, hoursAgo: 3),
            task("conversation", .draft, hoursAgo: 2, conversation: Self.conversation),
            task("answer", .pendingUser, hoursAgo: 9),
            task("running", .running, hoursAgo: 1)
        ])
        #expect(latest.rows.map(\.title) == ["answer", "running", "conversation", "finished"])
        #expect(latest.total == 3)
        #expect(latest.seeAllTitle == nil)
        let row = try #require(latest.rows.first { $0.title == "conversation" })
        #expect(row.state.title == "Draft")
        #expect(!row.isOnBoard)
        #expect(!row.isUnread)
    }

    @Test("The link counts the board, also when a draft takes the place of one of its tasks")
    func draftsDoNotHideTheLink() {
        let board = (0..<4).map { task("task \($0)", .completed, hoursAgo: Double($0) + 1) }
        let draft = task("conversation", .draft, hoursAgo: 0, conversation: Self.conversation)
        let latest = WorkspaceOverviewLatestTasks(tasks: board + [draft])
        #expect(latest.rows.map(\.title) == ["conversation", "task 0", "task 1", "task 2"])
        #expect(latest.seeAllTitle == "See all 4")
    }

    @Test("A draft without a conversation is neither listed nor counted")
    func emptyDraftsStayOut() {
        let latest = WorkspaceOverviewLatestTasks(tasks: [
            task("draft", .draft, hoursAgo: 0),
            task("failed", .failed, hoursAgo: 1)
        ])
        #expect(latest.rows.map(\.title) == ["failed"])
        #expect(latest.total == 1)
    }

    @Test("A closed task does not wait for the person, whatever its last run said")
    func closedTasksDoNotComeFirst() {
        let latest = WorkspaceOverviewLatestTasks(tasks: [
            task("closed", .pendingUser, hoursAgo: 5, isDone: true),
            task("finished", .completed, hoursAgo: 1)
        ])
        #expect(latest.rows.map(\.title) == ["finished", "closed"])
        #expect(latest.rows.last?.state.title == TaskPresentationState.closedColumnTitle)
    }

    @Test("The link to the board is there only when it shows more")
    func seeAll() {
        #expect(WorkspaceOverviewLatestTasks(tasks: []).rows.isEmpty)
        #expect(WorkspaceOverviewLatestTasks(tasks: []).seeAllTitle == nil)
        let four = (0..<4).map { task("task \($0)", .completed, hoursAgo: Double($0)) }
        #expect(WorkspaceOverviewLatestTasks(tasks: four).seeAllTitle == nil)
        let five = four + [task("task 4", .completed, hoursAgo: 4)]
        #expect(WorkspaceOverviewLatestTasks(tasks: five).seeAllTitle == "See all 5")
    }

    @Test("Equal dates keep one order, whatever order the store returns")
    func equalDatesAreStable() {
        let tasks = (0..<8).map { task("task \($0)", .completed, hoursAgo: 1) }
        let first = WorkspaceOverviewLatestTasks(tasks: tasks).rows.map(\.id)
        #expect(WorkspaceOverviewLatestTasks(tasks: tasks.reversed()).rows.map(\.id) == first)
    }

    @Test("A row uses the words of the board", arguments: [
        (TaskStatus.pendingUser, "Needs input"),
        (.running, "Running"),
        (.queued, "Queued"),
        (.completed, "Run finished"),
        (.failed, "Run failed"),
        (.cancelled, "Cancelled"),
        (.budgetExceeded, "Budget hit")
    ])
    func boardWords(status: TaskStatus, expected: String) {
        let row = WorkspaceOverviewTaskRow(task: task("a", status, hoursAgo: 0))
        #expect(row.state.title == expected)
        #expect(row.state.title == KanbanTaskCardView.outcomeLabel(for: status) ?? expected)
    }

    @Test("Unread marks a result nobody saw, and never repeats a state that asks")
    func unread() {
        #expect(WorkspaceOverviewTaskRow(task: task("a", .completed, hoursAgo: 0, isUnread: true)).isUnread)
        #expect(!WorkspaceOverviewTaskRow(task: task("b", .completed, hoursAgo: 0)).isUnread)
        #expect(!WorkspaceOverviewTaskRow(task: task("c", .pendingUser, hoursAgo: 0, isUnread: true)).isUnread)
        #expect(!WorkspaceOverviewTaskRow(task: task("d", .completed, hoursAgo: 0, isDone: true, isUnread: true)).isUnread)
    }
}
