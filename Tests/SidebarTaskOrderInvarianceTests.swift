import Foundation
import SwiftData
import Testing
import ASTRAModels
@testable import ASTRA

/// Pins the invariant that made it safe to drop `sort: \AgentTask.queuePosition`
/// from the task list of the bar, search, and workspace-home queries.
///
/// That sort was ordering on an unindexed column holding 0 for every row, so
/// SwiftData asked SQLite to build a temp B-tree and spill the whole result set
/// — 10+ MB of `goal` text included — to a temp file on every fetch, on the
/// main thread, inside the view transaction. Production stackshots caught 687
/// of 711 main-thread samples inside that sort while the user was typing.
///
/// Deleting it is only safe because every consumer re-sorts in Swift and none
/// of them depend on the order rows arrive in. These tests hold that line: if
/// someone later introduces a consumer that *does* care about fetch order, it
/// fails here rather than by silently reordering a list in production.
@Suite("Task lists are invariant to fetch order")
@MainActor
struct SidebarTaskOrderInvarianceTests {
    /// Every comparator in play falls through to `updatedAt`, so distinct
    /// timestamps make the expected output a total order. Ties would make
    /// "same output" untestable rather than untrue.
    private func makeOrderedTasks(workspace: Workspace) -> [AgentTask] {
        let specs: [(String, TaskStatus, Bool, Bool)] = [
            ("Running", .running, false, false),
            ("Pending", .pendingUser, false, false),
            ("Completed", .completed, false, false),
            ("Failed", .failed, false, false),
            ("Cancelled", .cancelled, false, false),
            ("Pinned", .completed, true, false),
            ("Closed", .completed, false, true),
            ("Queued", .queued, false, false),
            ("Draft", .draft, false, false)
        ]
        return specs.enumerated().map { index, spec in
            let task = makeTask(title: spec.0, goal: "Goal \(spec.0)", status: spec.1, workspace: workspace)
            task.isPinned = spec.2
            task.isDone = spec.3
            task.updatedAt = Date(timeIntervalSince1970: 1000 - Double(index * 10))
            if spec.1 == .completed || spec.1 == .failed {
                task.unreadAt = Date(timeIntervalSince1970: 2000 - Double(index * 10))
            }
            // The condition the deleted sort was nominally ordering by: real
            // stores hold 0 here for every row, which is exactly why the sort
            // produced nothing while costing a full external sort.
            task.queuePosition = 0
            return task
        }
    }

    /// Deterministic permutations rather than a shuffle, so a failure is
    /// reproducible instead of intermittent.
    private func permutations(of tasks: [AgentTask]) -> [[AgentTask]] {
        [
            tasks,
            tasks.reversed(),
            Array(tasks.dropFirst(3) + tasks.prefix(3)),
            tasks.enumerated().sorted { lhs, rhs in
                (lhs.offset % 2, lhs.offset) < (rhs.offset % 2, rhs.offset)
            }.map(\.element)
        ]
    }

    @Test("The All tasks page has the same groups and rows whatever order tasks arrive in")
    func allTasksPageIsOrderInvariant() {
        let workspace = makeWorkspace(name: "DEID JSL")
        let tasks = makeOrderedTasks(workspace: workspace)
        func rows(_ tasks: [AgentTask]) -> [[String]] {
            AllTasksContent(tasks: tasks, activities: [:]).sections.map { $0.rows.map(\.title) }
        }
        let expected = rows(tasks)
        #expect(expected.flatMap(\.self).contains("Pinned"))
        for permuted in permutations(of: tasks) {
            #expect(rows(permuted) == expected)
        }
    }

    @Test("The search overlay ranks the same results whatever order tasks arrive in")
    func searchPanelResultsAreOrderInvariant() {
        let workspace = makeWorkspace(name: "DEID JSL")
        let tasks = makeOrderedTasks(workspace: workspace)
        func rows(_ searchText: String, _ tasks: [AgentTask]) -> [PersistentIdentifier] {
            SearchPanelOverlayResults.navigationList(
                searchText: searchText, tasks: tasks, workspaces: [workspace]
            ).rowIDs
        }
        for searchText in ["", "Goal"] {
            let expected = rows(searchText, tasks)
            #expect(!expected.isEmpty)
            for permuted in permutations(of: tasks) {
                #expect(rows(searchText, permuted) == expected)
            }
        }
    }

    @Test("Every Kanban lane orders the same whatever order tasks arrive in")
    func kanbanLanesAreOrderInvariant() {
        let workspace = makeWorkspace(name: "DEID JSL")
        let tasks = makeOrderedTasks(workspace: workspace)

        for category in KanbanCategory.allCases {
            let expected = category.sortedTasks(from: tasks.filter { category.includes($0) })
            for permuted in permutations(of: tasks) {
                let actual = category.sortedTasks(from: permuted.filter { category.includes($0) })
                #expect(actual.map(\.id) == expected.map(\.id), "\(category.rawValue) lane reordered")
            }
        }
    }

    /// The Queued lane is the one place that still reads `queuePosition`, and
    /// with every row holding 0 — plus Swift's sort being unstable — its order
    /// was previously whatever the fetch happened to hand it. The `updatedAt`
    /// tiebreaker is what makes the lane above deterministic.
    @Test("The Queued lane falls back to updatedAt when queue positions tie")
    func queuedLaneBreaksTiesByRecency() {
        let workspace = makeWorkspace(name: "DEID JSL")
        let older = makeTask(title: "Older", status: .queued, workspace: workspace)
        older.updatedAt = Date(timeIntervalSince1970: 100)
        let newer = makeTask(title: "Newer", status: .queued, workspace: workspace)
        newer.updatedAt = Date(timeIntervalSince1970: 200)

        #expect(KanbanCategory.queued.sortedTasks(from: [older, newer]).map(\.title) == ["Newer", "Older"])
        #expect(KanbanCategory.queued.sortedTasks(from: [newer, older]).map(\.title) == ["Newer", "Older"])

        // An explicit position still wins over recency, so the field keeps
        // working the day something actually assigns one.
        older.queuePosition = 1
        newer.queuePosition = 2
        #expect(KanbanCategory.queued.sortedTasks(from: [newer, older]).map(\.title) == ["Older", "Newer"])
    }
}
