import Testing
import Foundation
import CoreGraphics
import ASTRAModels
@testable import ASTRA

/// Stress tests for pure layout math and search-overlay filtering: extreme and
/// non-finite scroll readings, and search filtering over thousands of tasks.
///
/// Opt-in: runs only with `RUN_UI_STRESS=1` (see `uiStressSuitesEnabled`).
@Suite(
    "UI stress: layout and search",
    .enabled(if: uiStressSuitesEnabled, "Set RUN_UI_STRESS=1 to run the UI stress suites")
)
struct UIStressLayoutAndSearchTests {
    // MARK: - Chat scroll metrics extremes

    @Test("parked always implies at-bottom across the value spectrum")
    func parkedImpliesAtBottom() {
        let readings: [CGFloat] = [
            -.infinity, -1_000_000, -5_000, -600, -40, -4.01, -4, -3.99, 0,
            1, 120, 600, 100_000, .infinity, .nan
        ]
        for reading in readings {
            let parked = ChatScrollMetrics.isParkedPastContent(bottomMinY: reading)
            let atBottom = ChatScrollMetrics.isAtBottom(bottomMinY: reading, viewportHeight: 600)
            if parked {
                #expect(atBottom, "reading \(reading): parked without reading as at-bottom")
            }
        }
        // Non-finite readings are "no measurement yet": never parked, treated
        // as at-bottom so the jump pill does not flash in.
        #expect(!ChatScrollMetrics.isParkedPastContent(bottomMinY: .nan))
        #expect(ChatScrollMetrics.isAtBottom(bottomMinY: .nan, viewportHeight: 600))
        #expect(!ChatScrollMetrics.isParkedPastContent(bottomMinY: -.infinity))
    }

    // MARK: - Search overlay at scale

    private static func searchFixture() -> (tasks: [AgentTask], workspaces: [Workspace]) {
        var workspaces: [Workspace] = []
        for index in 0..<1_500 {
            workspaces.append(makeWorkspace(name: "workspace-\(index)-\(index.isMultiple(of: 3) ? "alpha" : "beta")"))
        }
        var tasks: [AgentTask] = []
        for index in 0..<6_000 {
            let task = makeTask(
                title: "Task \(index) \(index.isMultiple(of: 2) ? "deploy" : "review") run",
                goal: "Goal body \(index) mentioning service-\(index % 97) and café-\(index % 13)",
                workspace: workspaces[index % workspaces.count]
            )
            task.updatedAt = Date(timeIntervalSince1970: Double(index))
            tasks.append(task)
        }
        return (tasks, workspaces)
    }

    @Test("search filtering over 6k tasks respects caps and stays within budget")
    @MainActor
    func searchFilteringAtScale() {
        let (tasks, workspaces) = Self.searchFixture()
        let queries = ["deploy", "review", "alpha", "service-13", "café", "zzz-no-match", "Task 59", "beta", "run", "workspace-1"]

        var totalResults = 0
        let elapsed = ContinuousClock().measure {
            for query in queries {
                let found = SearchPanelOverlayResults.navigationList(
                    searchText: query,
                    tasks: tasks,
                    workspaces: workspaces
                )
                let count = found.rows.filter(\.isTask).count
                #expect(count <= SearchPanelOverlayResults.taskLimit, "task results must stay capped for query \(query)")
                totalResults += count
            }
        }
        #expect(totalResults > 0)
        let recent = SearchPanelOverlayResults.navigationList(searchText: "", tasks: tasks, workspaces: workspaces)
        #expect(recent.rows.count == SearchPanelOverlayResults.recentLimit)
        // Ten keystrokes' worth of filtering; locally ~1s. This is main-thread
        // work in production, so a blowup here is directly visible latency —
        // see the findings report for the per-keystroke numbers.
        #expect(elapsed < .seconds(12), "10 filter passes took \(elapsed) across \(tasks.count) tasks")
    }

    @Test("workspace search results should be bounded like task results")
    @MainActor
    func workspaceSearchResultsShouldBeBounded() {
        // Workspace rows have a cap of their own so broad queries cannot
        // produce an unbounded SwiftUI overlay.
        let (tasks, workspaces) = Self.searchFixture()
        let matches = SearchPanelOverlayResults.navigationList(
            searchText: "workspace-",
            tasks: tasks,
            workspaces: workspaces
        ).rows.filter { !$0.isTask }
        #expect(matches.count == SearchPanelOverlayResults.workspaceLimit)
    }

    @Test("empty and whitespace queries fall back to bounded recents")
    @MainActor
    func emptyQueriesStayBounded() {
        let (tasks, workspaces) = Self.searchFixture()
        for query in ["", "   ", "\n\t"] {
            let found = SearchPanelOverlayResults.navigationList(searchText: query, tasks: tasks, workspaces: workspaces)
            #expect(found.rows.count <= SearchPanelOverlayResults.recentLimit)
            #expect(found.rows.allSatisfy { $0.isTask })
        }
    }
}
