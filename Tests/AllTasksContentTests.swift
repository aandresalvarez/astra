import Foundation
import SwiftData
import Testing
import ASTRAModels
import ASTRAPersistence
@testable import ASTRA

@Suite("All tasks content")
@MainActor
struct AllTasksContentTests {
    /// A fixed noon, so that no test depends on the time it runs at.
    private nonisolated static let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/New_York")!
        return calendar
    }()
    private nonisolated static let now = calendar.date(from: DateComponents(year: 2026, month: 6, day: 15, hour: 12))!

    private nonisolated static func daysAgo(_ days: Int, hour: Int = 9) -> Date {
        let day = calendar.date(byAdding: .day, value: -days, to: calendar.startOfDay(for: now))!
        return calendar.date(byAdding: .hour, value: hour, to: day)!
    }

    @MainActor
    private final class Store {
        let container: ModelContainer
        var context: ModelContext { container.mainContext }
        var requests: [TaskTurnRequest] = []

        init() throws {
            container = try ModelContainer(
                for: ASTRASchema.current, configurations: ModelConfiguration(isStoredInMemoryOnly: true)
            )
        }

        func workspace(_ name: String) -> Workspace {
            let workspace = Workspace(name: name, primaryPath: "")
            context.insert(workspace)
            return workspace
        }

        @discardableResult
        func task(
            _ title: String,
            _ status: TaskStatus = .completed,
            in workspace: Workspace? = nil,
            done: Bool = false,
            unread: Bool = false,
            pinned: Bool = false,
            date: Date = AllTasksContentTests.daysAgo(1),
            request: TaskTurnRequestState? = nil,
            submittedAt: Date? = nil,
            blocker: String? = nil
        ) -> AgentTask {
            let task = AgentTask(title: title, goal: "example")
            context.insert(task)
            task.workspace = workspace
            task.status = status
            task.isDone = done
            task.isPinned = pinned
            task.unreadAt = unread ? date : nil
            task.createdAt = AllTasksContentTests.daysAgo(100)
            task.updatedAt = date
            task.completedAt = task.isTerminal ? date : nil
            if let request {
                let live = TaskTurnRequest(task: task, messageEventID: UUID(), sequence: 1, state: request)
                if let submittedAt { live.submittedAt = submittedAt }
                live.blockerSummary = blocker
                context.insert(live)
                requests.append(live)
            }
            return task
        }

        func activities(_ tasks: [AgentTask]) -> [PersistentIdentifier: TaskActivityPresentation] {
            TaskActivityPresentation.resolveByOwner(tasks: tasks, requests: requests)
        }

        func content(_ tasks: [AgentTask]? = nil) throws -> AllTasksContent {
            let tasks = try tasks ?? context.fetch(FetchDescriptor<AgentTask>(sortBy: [SortDescriptor(\.title)]))
            return AllTasksContent(
                tasks: tasks, activities: activities(tasks),
                now: AllTasksContentTests.now, calendar: AllTasksContentTests.calendar
            )
        }
    }

    private func titles(_ sections: [AllTasksSection]) -> [AllTasksGroup: [String]] {
        Dictionary(uniqueKeysWithValues: sections.map { ($0.group, $0.rows.map(\.title)) })
    }

    // MARK: Groups

    @Test("Each task is in the first group that fits, and the groups keep their order")
    func groups() throws {
        let store = try Store()
        let decision = RuntimeWorkspaceReviewWording.decisionPrefix + "2 earlier runs still hold this workspace."
        store.task("asks", .pendingUser)
        store.task("asks, unread and pinned", .pendingUser, unread: true, pinned: true)
        store.task("waits for a decision", .completed, request: .waitingForResource, blocker: decision)
        store.task("runs", .running)
        store.task("runs, unread and pinned", .running, unread: true, pinned: true)
        store.task("asks while it runs", .pendingUser, request: .running)
        store.task("answered", .running, request: .running)
        store.task("closed, its follow-up runs", .completed, done: true, request: .running)
        store.task("waits", .completed, request: .waitingForWorker)
        store.task("back in the queue", .queued, pinned: true)
        store.task("new result under a waiting message", .completed, unread: true, request: .waitingForWorker)
        store.task("new", .completed, unread: true)
        store.task("new failure, pinned and old", .failed, unread: true, pinned: true, date: Self.daysAgo(40))
        store.task("pinned", .completed, pinned: true)
        store.task("pinned and old", .completed, pinned: true, date: Self.daysAgo(40))
        store.task("recent", .completed)
        store.task("cancelled", .cancelled, date: Self.daysAgo(7, hour: 0))
        store.task("old", .completed, date: Self.daysAgo(8, hour: 23))
        store.task("closed", .completed, done: true)
        store.task("closed and pinned", .completed, done: true, pinned: true)
        store.task("closed question", .pendingUser, done: true, unread: true)
        store.task("draft", .draft)
        store.task("pinned draft", .draft, pinned: true)

        let content = try store.content()
        #expect(content.sections.map(\.group) == AllTasksGroup.allCases)
        let found = titles(content.sections).mapValues(Set.init)
        #expect(found == [
            .needsYou: ["asks", "asks, unread and pinned", "asks while it runs", "waits for a decision"],
            .running: ["runs", "runs, unread and pinned", "answered", "closed, its follow-up runs"],
            .queued: ["waits", "back in the queue", "new result under a waiting message"],
            .newResults: ["new", "new failure, pinned and old"],
            .pinned: ["pinned", "pinned and old"],
            .thisWeek: ["recent", "cancelled"],
            .older: ["old"],
            .closed: ["closed", "closed and pinned", "closed question"]
        ])
    }

    @Test("Every state of a task has one place, and the first four groups are the counts of the bar")
    func countsEqualTheBar() throws {
        let store = try Store()
        let workspace = store.workspace("Example reports")
        let requests: [TaskTurnRequestState?] = [
            nil, .running, .admitted, .waitingForWorker, .waitingForResource
        ]
        for status in TaskStatus.allCases {
            for request in requests {
                for flags in 0..<16 {
                    store.task(
                        "Example", status, in: flags & 8 == 0 ? workspace : nil,
                        done: flags & 1 != 0, unread: flags & 2 != 0, pinned: flags & 4 != 0,
                        request: request
                    )
                }
            }
        }
        let tasks = try store.context.fetch(FetchDescriptor<AgentTask>())
        let content = try store.content(tasks)
        let ids = content.sections.flatMap { $0.rows.map(\.id) }
        #expect(Set(ids).count == ids.count)

        let total = WorkspaceBarActivity.counts(tasks: tasks, activities: store.activities(tasks)).total
        func count(_ group: AllTasksGroup) -> Int { content.sections.first { $0.group == group }?.rows.count ?? 0 }
        #expect(count(.needsYou) == total.needsYou)
        #expect(count(.running) == total.live.running)
        #expect(count(.queued) == total.live.waiting)
        #expect(count(.newResults) == total.unread)
        #expect(total.needsYou > 0 && total.live.running > 0 && total.live.waiting > 0 && total.unread > 0)

        // Only a quiet draft has no place.
        let missing = tasks.filter { !ids.contains($0.persistentModelID) }
        #expect(missing.allSatisfy { $0.status == .draft })
        #expect(!missing.isEmpty)
    }

    @Test("The first day of the week is the rule of the other lists, also when the clocks change")
    func weekAgreesWithTheOtherLists() {
        let calendar = Self.calendar
        for (month, day) in [(6, 15), (3, 10), (11, 3), (1, 4)] {
            let now = calendar.date(from: DateComponents(year: 2026, month: month, day: day, hour: 15))!
            let first = AllTasksContent.firstRecentDay(now: now, calendar: calendar)
            for hours in 0..<(10 * 24) {
                let date = now.addingTimeInterval(TimeInterval(-hours * 3600))
                #expect((date < first) == TaskLastActivity.isOlderThanAWeek(date, now: now, calendar: calendar))
            }
        }
    }

    @Test("The newest task is first; running tasks go by the start of their work and stay in place")
    func order() throws {
        let store = try Store()
        store.task("a", date: Self.daysAgo(3))
        store.task("b", date: Self.daysAgo(1))
        store.task("c", date: Self.daysAgo(2))
        store.task("d", date: Self.daysAgo(2))
        let first = store.task("first", .running, date: Self.now, request: .running, submittedAt: Self.daysAgo(0, hour: 8))
        store.task("second", .running, date: Self.daysAgo(0), request: .running, submittedAt: Self.daysAgo(0, hour: 9))

        let before = try store.content()
        #expect(titles(before.sections)[.thisWeek] == ["b", "c", "d", "a"])
        #expect(titles(before.sections)[.running] == ["second", "first"])

        // A piece of a streamed answer: the same minute, so nothing on the page changes.
        first.updatedAt = Self.now.addingTimeInterval(20)
        #expect(try store.content() == before)
        first.updatedAt = Self.now.addingTimeInterval(70)
        let after = try store.content()
        #expect(after != before)
        #expect(titles(after.sections)[.running] == ["second", "first"])
    }

    @Test("A row has what it draws, and a task without a workspace has a row too")
    func rowValues() throws {
        let store = try Store()
        let workspace = store.workspace("Example site")
        store.task("in a workspace", .failed, in: workspace, date: Self.daysAgo(2))
        store.task("in none", .completed, pinned: true)
        store.task("waits", .completed, in: workspace, request: .waitingForWorker)

        let rows = try store.content().sections.flatMap(\.rows)
        let failed = try #require(rows.first { $0.title == "in a workspace" })
        #expect(failed.workspace == AllTasksRow.Workspace(
            id: workspace.id, name: "Example site", tile: WorkspaceTileLook(workspace)
        ))
        #expect(failed.date == Self.daysAgo(2))
        #expect(failed.liveState == nil)
        let loose = try #require(rows.first { $0.title == "in none" })
        #expect(loose.workspace == nil)
        #expect(loose.isPinned)
        #expect(rows.first { $0.title == "waits" }?.liveState != nil)
    }

    @Test("A task of an archived workspace is not on the page, until the workspace is restored")
    func archivedWorkspace() throws {
        let store = try Store()
        let site = store.workspace("Example site"), old = store.workspace("Old site")
        store.task("in use", in: site)
        store.task("asks", .pendingUser, in: old, unread: true)
        store.task("old pin", in: old, pinned: true)
        store.task("in none")
        old.archivedAt = Self.now
        #expect(try store.content().sections.flatMap(\.rows).map(\.title).sorted() == ["in none", "in use"])
        old.archivedAt = nil
        #expect(try store.content().sections.flatMap(\.rows).count == 4)
    }

    @Test("Only a workspace in use can get a new task, with the tile a person chose")
    func newTaskChoices() throws {
        let store = try Store()
        let site = store.workspace("Example site"), old = store.workspace("Old site")
        site.tileLetters = "ZZ"
        old.archivedAt = Self.now
        let choices = AllTasksWorkspaceChoice.choices(for: [old, site]) { $0 }
        #expect(choices.map(\.id) == [site.id])
        #expect(choices.first?.tile.letters == "ZZ")
    }

    @Test("A message that waits for the person says what it asks")
    func decision() throws {
        let store = try Store()
        let question = "2 earlier runs still hold this workspace."
        store.task("asks", request: .waitingForResource, blocker: RuntimeWorkspaceReviewWording.decisionPrefix + question)
        store.task("waits", request: .waitingForResource, blocker: "Another task uses this folder.")
        let rows = try store.content().sections.flatMap(\.rows)
        #expect(rows.first { $0.title == "asks" }?.decision == question)
        #expect(rows.first { $0.title == "waits" }?.decision == nil)
    }

    @Test("A rename or a new model does not make a finished task recent")
    func editsDoNotMakeATaskRecent() throws {
        let store = try Store()
        store.task("old", date: Self.daysAgo(30)).updatedAt = Self.now
        #expect(try store.content().sections.map(\.group) == [.older])
    }

    // MARK: Finding

    @Test("A search looks at names and workspaces, and only a search shows closed tasks")
    func finding() throws {
        let store = try Store()
        let reports = store.workspace("Example réports")
        let site = store.workspace("Example site")
        store.task("Monthly summary", in: reports)
        store.task("Old summary", in: site, date: Self.daysAgo(40))
        store.task("Closed summary", in: site, done: true)
        store.task("Landing page", in: site, unread: true)
        store.task("Loose summary")

        let content = try store.content()
        #expect(content.sections(matching: "  ").map(\.group) == [.newResults, .thisWeek, .older])
        #expect(titles(content.sections(matching: "SUMMARY")) == [
            .thisWeek: ["Loose summary", "Monthly summary"], .older: ["Old summary"], .closed: ["Closed summary"]
        ])
        #expect(content.sections(matching: "summary").last?.group == .closed)
        #expect(titles(content.sections(matching: " reports ")) == [.thisWeek: ["Monthly summary"]])
        #expect(content.sections(matching: "nothing like this").isEmpty)
    }

    @Test("Older is closed until it is opened, and open while the person searches")
    func olderIsClosed() throws {
        let store = try Store()
        store.task("recent")
        store.task("old", date: Self.daysAgo(30))
        store.task("older", date: Self.daysAgo(31))
        let sections = try store.content().sections(matching: "")
        func lines(open: Bool, finding: Bool) -> [String] {
            AllTasksItem.items(of: sections, isOlderOpen: open, isFinding: finding).map {
                switch $0 {
                case .group(let group, let count, let isOpen):
                    "\(group.title) \(count) \(isOpen.map { $0 ? "open" : "closed" } ?? "fixed")"
                case .task(let row, let isFirst, let isLast):
                    "\(row.title) \(isFirst) \(isLast)"
                }
            }
        }
        #expect(lines(open: false, finding: false) == [
            "This week 1 fixed", "recent true true", "Older 2 closed"
        ])
        #expect(lines(open: true, finding: false) == [
            "This week 1 fixed", "recent true true", "Older 2 open", "old true false", "older false true"
        ])
        #expect(lines(open: false, finding: true).contains("Older 2 fixed"))
        #expect(lines(open: false, finding: true).last == "older false true")
    }

    @Test("A redraw does not filter again; a new text, an opened group and a changed task do")
    func itemsAreKept() throws {
        let store = try Store()
        let task = store.task("recent")
        store.task("old", date: Self.daysAgo(30))
        let content = try store.content()
        let cache = AllTasksItemCache()
        for _ in 0..<5 { _ = cache.items(of: content, matching: "", isOlderOpen: false) }
        #expect(cache.buildCountForTesting == 1)
        _ = cache.items(of: content, matching: " ", isOlderOpen: false)
        #expect(cache.buildCountForTesting == 1)
        #expect(cache.items(of: content, matching: "rec", isOlderOpen: false).count == 2)
        #expect(cache.items(of: content, matching: "", isOlderOpen: true).count == 4)
        #expect(cache.buildCountForTesting == 3)
        task.isPinned = true
        #expect(cache.items(of: try store.content(), matching: "", isOlderOpen: true).first?.id == .group(.pinned))
        #expect(cache.buildCountForTesting == 4)
    }

    @Test("Arrow keys go from task to task, past the titles, and stop at the ends")
    func arrowKeys() throws {
        let store = try Store()
        store.task("pinned", pinned: true)
        store.task("recent")
        store.task("old", date: Self.daysAgo(30))
        let items = AllTasksItem.items(of: try store.content().sections, isOlderOpen: true, isFinding: false)
        let ids = items.compactMap { $0.row?.id }
        #expect(ids.count == 3)
        #expect(AllTasksItem.moved(from: nil, by: 1, in: items) == ids[0])
        #expect(AllTasksItem.moved(from: ids[0], by: 1, in: items) == ids[1])
        #expect(AllTasksItem.moved(from: ids[1], by: 1, in: items) == ids[2])
        #expect(AllTasksItem.moved(from: ids[2], by: 1, in: items) == ids[2])
        #expect(AllTasksItem.moved(from: ids[0], by: -1, in: items) == ids[0])
        #expect(AllTasksItem.moved(from: ids[0], by: 1, in: []) == nil)
    }

    // MARK: New task

    @Test("New task lists the workspaces in the order of the bar, without a deleted one")
    func workspaceChoices() throws {
        let store = try Store()
        let names = ["Delta", "Alpha", "Charlie", "Bravo", "Gone"]
        let workspaces = names.map(store.workspace)
        workspaces[2].isStarred = true
        try store.context.save()
        store.context.delete(workspaces[4])
        try store.context.save()

        let preferences = WorkspaceBarPreferences(defaults: InMemoryDefaults())
        let choices = AllTasksWorkspaceChoice.choices(for: workspaces, ordered: preferences.ordered)
        #expect(choices.map(\.name) == ["Charlie", "Alpha", "Bravo", "Delta"])
        #expect(choices.map(\.id) == preferences.ordered(Array(workspaces.dropLast())).map(\.id))

        #expect(AllTasksWorkspaceList.moved(from: choices[0].id, by: 1, in: choices) == choices[1].id)
        #expect(AllTasksWorkspaceList.moved(from: choices[3].id, by: 1, in: choices) == choices[3].id)
        #expect(AllTasksWorkspaceList.moved(from: nil, by: 1, in: choices) == choices[0].id)
        #expect(AllTasksWorkspaceList.moved(from: nil, by: 1, in: []) == nil)
    }

    // MARK: The row of the bar

    @Test("The row of the bar draws three counts, and says the fourth in words")
    func barRow() {
        let activity = WorkspaceBarActivity(
            needsYou: 1, live: SidebarWorkspaceActivityCounts(running: 2, waiting: 3), unread: 4)
        #expect(WorkspaceBarAllTasksRow.shown(activity) == WorkspaceBarActivity(
            needsYou: 1, live: SidebarWorkspaceActivityCounts(running: 2), unread: 4))
        let onlyWaiting = WorkspaceBarActivity(live: SidebarWorkspaceActivityCounts(waiting: 3))
        #expect(WorkspaceBarAllTasksRow.shown(onlyWaiting).isEmpty)
        #expect(!onlyWaiting.summary.isEmpty)
        #expect(WorkspaceBarText.tooltip(name: WorkspaceBarAllTasksRow.title, path: "", activity: onlyWaiting)
            == "All tasks\n\(onlyWaiting.summary)")
    }

    @Test("Opening the page again starts it afresh")
    func pageState() {
        let state = AllTasksPageState()
        state.text = "report"
        state.isOlderOpen = true
        let visit = state.visit
        state.open()
        #expect(state.text.isEmpty)
        #expect(!state.isOlderOpen)
        #expect(state.visit == visit + 1)
    }

    // MARK: Width

    @Test("A narrow page gives up the reason first, and then the length of the workspace name")
    func layout() {
        let wide = AllTasksLayout(pageWidth: 1100)
        let medium = AllTasksLayout(pageWidth: 800)
        let narrow = AllTasksLayout(pageWidth: 700)
        #expect(wide.showsReason)
        #expect(!medium.showsReason && medium.workspaceWidth == wide.workspaceWidth)
        #expect(!narrow.showsReason && narrow.workspaceWidth < medium.workspaceWidth)
    }

    @Test("A long name leaves room for the reason, and a short one gives it the rest")
    func titleAndReason() {
        let long = AllTasksTitleLayout.widths(available: 416, title: 900, reason: 900)
        #expect(long.reason >= 150)
        #expect(long.title + long.reason + AllTasksTitleLayout.spacing <= 416.5)
        let short = AllTasksTitleLayout.widths(available: 416, title: 100, reason: 900)
        #expect(short.title == 100)
        #expect(abs(short.reason - 300) < 0.5)
        #expect(AllTasksTitleLayout.widths(available: 416, title: 900, reason: nil).title == 416)
        #expect(AllTasksTitleLayout.widths(available: 416, title: 300, reason: 40).title == 300)
    }
}
