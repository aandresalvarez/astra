import Foundation
import SwiftData
import Testing
import ASTRAModels
@testable import ASTRA

@Suite("Search panel with workspace navigation")
@MainActor
struct SearchPanelNavigationResultsTests {
    private func task(
        _ title: String, minute: Int, goal: String = "", in workspace: Workspace? = nil,
        status: TaskStatus = .completed, isPinned: Bool = false, isDone: Bool = false
    ) -> AgentTask {
        let task = AgentTask(title: title, goal: goal, workspace: workspace)
        task.status = status
        task.isPinned = isPinned
        task.isDone = isDone
        task.createdAt = .distantPast
        task.updatedAt = Date(timeIntervalSince1970: TimeInterval(minute * 60))
        if task.isTerminal { task.completedAt = task.updatedAt }
        return task
    }

    private func list(
        _ searchText: String, _ tasks: [AgentTask], _ workspaces: [Workspace] = []
    ) -> SearchPanelList {
        SearchPanelOverlayResults.navigationList(searchText: searchText, tasks: tasks, workspaces: workspaces)
    }

    /// The panel before anything is typed.
    private func list(_ tasks: [AgentTask]) -> SearchPanelList {
        list("", tasks)
    }

    private func titles(_ list: SearchPanelList, _ group: SearchPanelList.Group) -> [String]? {
        list.sections.first { $0.group == group }?.rows.map(\.title)
    }

    // MARK: Before typing

    @Test("Pinned tasks come first and are not repeated under the recent ones")
    func pinnedThenRecent() {
        let found = list([
            task("Old pin", minute: 1, isPinned: true),
            task("New", minute: 9),
            task("New pin", minute: 8, isPinned: true),
            task("Closed pin", minute: 7, isPinned: true, isDone: true),
            task("Old", minute: 2)
        ])
        #expect(found.sections.map(\.group.title) == ["Pinned", "Recent tasks"])
        #expect(titles(found, .pinned) == ["New pin", "Old pin"])
        #expect(titles(found, .recent) == ["New", "Closed pin", "Old"])
        #expect(found.rows.map(\.title) == ["New pin", "Old pin", "New", "Closed pin", "Old"])
    }

    @Test("A section without rows does not show")
    func emptySections() {
        #expect(list([task("Only", minute: 1)]).sections.map(\.group) == [.recent])
        #expect(list([task("Only", minute: 1, isPinned: true)]).sections.map(\.group) == [.pinned])
        #expect(list([]).sections.isEmpty)
        #expect(list("  ", [task("Only", minute: 1)], [Workspace(name: "Example", primaryPath: "/tmp")])
            .sections.map(\.group) == [.recent])
    }

    @Test("Both lists are short, and a pinned task without a place counts as a recent one")
    func limits() {
        let pins = (0..<10).map { task("Pin \($0)", minute: 100 + $0, isPinned: true) }
        let others = (0..<20).map { task("Task \($0)", minute: $0) }
        let found = list(others + pins)
        #expect(titles(found, .pinned) == (2..<10).reversed().map { "Pin \($0)" })
        #expect(titles(found, .recent)?.prefix(3) == ["Pin 1", "Pin 0", "Task 19"])
        #expect(titles(found, .recent)?.count == 9)
    }

    @Test("A task is as recent as its last run, not as its last rename")
    func recentMeansActivity() {
        let renamed = task("Renamed", minute: 1)
        renamed.updatedAt = Date(timeIntervalSince1970: 99_999)
        #expect(titles(list([renamed, task("Ran", minute: 5)]), .recent) == ["Ran", "Renamed"])
    }

    // MARK: After typing

    @Test("Workspaces come before tasks")
    func workspacesFirst() {
        let reports = Workspace(name: "Reports", primaryPath: "/tmp/a")
        let found = list("report", [task("Weekly report", minute: 1)], [reports])
        #expect(found.sections.map(\.group.title) == ["Workspaces", "Tasks"])
        #expect(found.rows.map(\.title) == ["Reports", "Weekly report"])
    }

    @Test("A workspace whose name matches comes before one whose folder matches")
    func workspaceNameFirst() {
        let found = list("alpha", [], [
            Workspace(name: "Beta", primaryPath: "/tmp/alpha"),
            Workspace(name: "Zebra alpha", primaryPath: "/tmp/z"),
            Workspace(name: "Alpha", primaryPath: "/tmp/a"),
            Workspace(name: "Other", primaryPath: "/tmp/o")
        ])
        #expect(titles(found, .workspaces) == ["Alpha", "Zebra alpha", "Beta"])
        let many = (0..<30).map { Workspace(name: "Shared \($0)", primaryPath: "/tmp/\($0)") }
        #expect(titles(list("shared", [], many), .workspaces)?.count == 5)
    }

    @Test("Tasks with the text in the title come before those with it in the goal or the workspace")
    func titleMatchesFirst() {
        let named = Workspace(name: "Alpha client", primaryPath: "/tmp/a")
        let inFolder = Workspace(name: "Other", primaryPath: "/tmp/alpha")
        let found = list("ALPHA", [
            task("Goal", minute: 9, goal: "the alpha release"),
            task("Old alpha", minute: 1),
            task("In workspace", minute: 7, in: named),
            task("In folder", minute: 8, in: inFolder),
            task("New alpha", minute: 2),
            task("Nothing", minute: 10, goal: "beta")
        ])
        #expect(titles(found, .tasks) == ["New alpha", "Old alpha", "Goal", "In folder", "In workspace"])
    }

    @Test("The list is full after twelve tasks, the newest of each kind")
    func taskLimit() {
        let titled = (0..<10).map { task("alpha \($0)", minute: $0) }
        let inGoal = (0..<10).map { task("Goal \($0)", minute: 50 + $0, goal: "alpha") }
        #expect(titles(list("alpha", inGoal + titled), .tasks)
            == (0..<10).reversed().map { "alpha \($0)" } + ["Goal 9", "Goal 8"])
        let many = (0..<30).map { task("alpha \($0)", minute: $0) }
        #expect(titles(list("alpha", many + inGoal), .tasks) == (18..<30).reversed().map { "alpha \($0)" })
    }

    @Test("Equal dates keep one order, whatever order the store returns")
    func equalDatesAreStable() {
        let tasks = (0..<30).map { task("alpha \($0)", minute: 1, goal: "beta", isPinned: $0 % 2 == 0) }
        for text in ["", "alpha", "beta"] {
            #expect(list(text, tasks).rowIDs == list(text, tasks.reversed()).rowIDs)
        }
    }

    // MARK: Rows

    @Test("A row says where its task is, and marks a new result but not a question")
    func rowContent() throws {
        let workspace = Workspace(name: "Example", primaryPath: "/tmp/example")
        let result = task("Result", minute: 1, in: workspace)
        let question = task("Question", minute: 2, in: workspace, status: .pendingUser)
        for task in [result, question] { task.unreadAt = Date() }
        let row = try #require(list([result]).rows.first)
        #expect(row.workspaceName == "Example")
        #expect(row.tile == WorkspaceTileLook(workspace))
        #expect(!row.isArchived)
        #expect(row.hasNewResult)
        #expect(list([question]).rows.map(\.hasNewResult) == [false])
        #expect(list([task("Alone", minute: 1)]).rows.map(\.workspaceName) == [nil])
    }

    // MARK: Archived workspaces

    private func archived(_ name: String) -> Workspace {
        let workspace = Workspace(name: name, primaryPath: "/tmp/\(name)")
        workspace.archivedAt = Date()
        return workspace
    }

    @Test("Without a text nothing of an archived workspace is in the list")
    func archivedBeforeTyping() {
        let old = archived("Old site"), site = Workspace(name: "Site", primaryPath: "/tmp/site")
        let tasks = [
            task("Old pin", minute: 9, in: old, isPinned: true), task("Old task", minute: 8, in: old),
            task("Task", minute: 1, in: site), task("Loose", minute: 2)
        ]
        #expect(list("", tasks, [old, site]).rows.map(\.title) == ["Loose", "Task"])
    }

    @Test("A search finds archived workspaces after all others, with a mark")
    func archivedWorkspacesComeLast() {
        let old = archived("Alpha old"), path = Workspace(name: "Zebra", primaryPath: "/tmp/alpha")
        let site = Workspace(name: "Alpha site", primaryPath: "/tmp/site")
        let found = list("alpha", [], [old, path, site])
        #expect(titles(found, .workspaces) == ["Alpha site", "Zebra", "Alpha old"])
        #expect(found.rows.map(\.isArchived) == [false, false, true])
        // They take no place from the others.
        let many = (0..<SearchPanelOverlayResults.workspaceLimit).map {
            Workspace(name: "Alpha \($0)", primaryPath: "/tmp/\($0)")
        }
        #expect(list("alpha", [], [old] + many).rows.allSatisfy { !$0.isArchived })
    }

    @Test("Their tasks come after the others, whatever matches, and never ask for anything")
    func archivedTasksComeLast() throws {
        let old = archived("Old site"), site = Workspace(name: "Site", primaryPath: "/tmp/site")
        let result = task("alpha result", minute: 9, in: old)
        result.unreadAt = Date()
        let tasks = [
            result, task("Goal", minute: 1, goal: "alpha", in: site), task("alpha", minute: 2, in: site),
            task("Old goal", minute: 8, goal: "alpha", in: old)
        ]
        let found = list("alpha", tasks, [old, site])
        #expect(titles(found, .tasks) == ["alpha", "Goal", "alpha result", "Old goal"])
        #expect(found.rows.map(\.isArchived) == [false, false, true, true])
        let row = try #require(found.rows.first { $0.title == "alpha result" })
        #expect(row.workspaceName == "Old site")
        #expect(!row.isUnread && !row.hasNewResult)

        let many = (0..<SearchPanelOverlayResults.taskLimit).map { task("alpha \($0)", minute: $0, in: site) }
        #expect(list("alpha", [result] + many, [old, site]).rows.allSatisfy { !$0.isArchived })

        // Restored, it is a task like the others.
        old.archivedAt = nil
        #expect(titles(list("alpha", tasks, [old, site]), .tasks)?.first == "alpha result")
        #expect(list("", tasks, [old, site]).rows.contains { $0.hasNewResult })
    }

    @Test("The panel is as high as its rows, up to a limit")
    func height() {
        func height(_ count: Int) -> CGFloat {
            SearchPanelNavigationMetrics.listHeight(of: list((0..<count).map { task("Task \($0)", minute: $0) }))
        }
        #expect(height(2) - height(1) == SearchPanelNavigationMetrics.rowHeight)
        #expect(height(0) == SearchPanelNavigationMetrics.emptyHeight)
        let pins = (0..<9).map { task("Pin \($0)", minute: $0, isPinned: true) }
        let full = list(pins + (0..<9).map { task("Task \($0)", minute: $0) })
        #expect(SearchPanelNavigationMetrics.listHeight(of: full) == SearchPanelNavigationMetrics.maximumListHeight)
    }

    // MARK: Pins

    @Test("A pin moves the task to the other section and does not make it newer")
    func pinning() throws {
        let container = try ModelContainer(
            for: ASTRASchema.current, configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        let context = container.mainContext
        context.autosaveEnabled = false
        let old = task("Old", minute: 1), new = task("New", minute: 2)
        [old, new].forEach(context.insert)
        let before = old.updatedAt

        TaskPinning.toggle(old, in: context)
        #expect(old.isPinned)
        #expect(old.updatedAt == before)
        #expect(list([old, new]).rows.map(\.title) == ["Old", "New"])

        TaskPinning.toggle(old, in: context)
        #expect(old.updatedAt == before)
        #expect(list([old, new]).rows.map(\.title) == ["New", "Old"])
    }
}
