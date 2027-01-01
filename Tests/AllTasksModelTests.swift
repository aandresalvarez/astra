import AppKit
import SwiftData
import SwiftUI
import Testing
import ASTRAModels
import ASTRAPersistence
@testable import ASTRA

/// The groups while the page is on screen, and the page itself in a window.
@Suite("All tasks model", .serialized)
@MainActor
struct AllTasksModelTests {
    /// Retained for the process: a view that outlives its container traps in a
    /// later suite.
    private static var retained: [ModelContainer] = []

    private func makeContext() throws -> ModelContext {
        let container = try ModelContainer(
            for: ASTRASchema.current, configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        Self.retained.append(container)
        return container.mainContext
    }

    private func task(
        _ title: String, _ status: TaskStatus = .completed, in workspace: Workspace?, _ context: ModelContext
    ) -> AgentTask {
        let task = AgentTask(title: title, goal: "example")
        context.insert(task)
        task.workspace = workspace
        task.status = status
        return task
    }

    private func titles(_ model: WorkspaceBarActivityModel) -> [AllTasksGroup: [String]]? {
        model.allTasks.map { content in
            Dictionary(uniqueKeysWithValues: content.sections.map { ($0.group, $0.rows.map(\.title)) })
        }
    }

    /// Lets the window draw. The run loop cannot be named inside an async test.
    private func turnRunLoop() {
        RunLoop.current.run(until: Date().addingTimeInterval(0.005))
    }

    private final class Counter: @unchecked Sendable {
        var value = 0
    }

    @Test("The groups exist only while a page shows them, and not before the tasks are known")
    func onlyOnScreen() throws {
        let context = try makeContext()
        _ = task("Example", in: nil, context)
        try context.save()
        let model = WorkspaceBarActivityModel()
        model.showAllTasks()
        #expect(model.allTasks == nil)
        model.taskStore.loadIfNeeded(context: context)
        model.refresh(requests: [])
        #expect(titles(model) == [.thisWeek: ["Example"]])

        // A new page can come before the old one is gone.
        model.showAllTasks()
        model.hideAllTasks()
        #expect(model.allTasks != nil)
        model.hideAllTasks()
        #expect(model.allTasks == nil)
        model.refresh(requests: [])
        model.refreshAllTasks()
        #expect(model.allTasks == nil)

        model.showAllTasks()
        #expect(titles(model) == [.thisWeek: ["Example"]])
        model.stop()
        #expect(model.allTasks == nil)
    }

    @Test("A streamed answer publishes nothing to the page")
    func streamedAnswer() throws {
        let context = try makeContext()
        let workspace = Workspace(name: "Example reports", primaryPath: "")
        context.insert(workspace)
        let running = task("Running", .running, in: workspace, context)
        let minute = Date(timeIntervalSinceReferenceDate: (Date().timeIntervalSinceReferenceDate / 60).rounded(.down) * 60)
        running.updatedAt = minute
        try context.save()
        let model = WorkspaceBarActivityModel()
        model.taskStore.loadIfNeeded(context: context)
        model.refresh(requests: [])
        model.showAllTasks()

        let published = Counter()
        withObservationTracking {
            _ = model.allTasks
            _ = model.total
        } onChange: { published.value += 1 }
        for second in 1..<30 {
            running.updatedAt = minute.addingTimeInterval(TimeInterval(second))
            model.refresh(requests: [])
        }
        #expect(published.value == 0)
        running.title = "Another name"
        model.refresh(requests: [])
        #expect(published.value == 1)
        #expect(titles(model) == [.running: ["Another name"]])
    }

    @Test("The total of the bar has the tasks of every workspace and of none")
    func total() throws {
        let context = try makeContext()
        let reports = Workspace(name: "Example reports", primaryPath: "")
        let site = Workspace(name: "Example site", primaryPath: "")
        context.insert(reports)
        context.insert(site)
        _ = task("a", .pendingUser, in: reports, context)
        _ = task("b", .running, in: site, context)
        _ = task("c", .running, in: nil, context)
        task("d", .failed, in: nil, context).unreadAt = Date()
        try context.save()
        let model = WorkspaceBarActivityModel()
        model.taskStore.loadIfNeeded(context: context)
        model.refresh(requests: [])
        #expect(model.total == WorkspaceBarActivity(
            needsYou: 1, live: SidebarWorkspaceActivityCounts(running: 2), unread: 1))
        #expect(model.byWorkspace.values.reduce(WorkspaceBarActivity(), +) == WorkspaceBarActivity(
            needsYou: 1, live: SidebarWorkspaceActivityCounts(running: 1)))
        model.stop()
        #expect(model.total.isEmpty)
    }

    @Test("The page and the total follow an archive and a restore, and the open workspace keeps its tasks")
    func archiveAndRestore() throws {
        let context = try makeContext()
        let old = Workspace(name: "Old site", primaryPath: "")
        context.insert(old)
        let asks = task("Asks", .pendingUser, in: old, context)
        try context.save()
        let model = WorkspaceBarActivityModel()
        model.taskStore.loadIfNeeded(context: context)
        model.refresh(requests: [])
        model.showAllTasks()
        #expect(model.total == WorkspaceBarActivity(needsYou: 1))

        old.archivedAt = Date()
        try context.save()
        turnRunLoop()
        model.refresh(requests: [])
        #expect(model.total.isEmpty)
        #expect(titles(model)?.isEmpty == true)
        // Its own pages still show them.
        #expect(model.taskCount(in: old.id) == 1)
        #expect(model.pickerEntries(in: old, requests: []).count == 1)
        #expect(model.task(asks.persistentModelID) === asks)

        old.archivedAt = nil
        try context.save()
        turnRunLoop()
        model.refresh(requests: [])
        #expect(model.total == WorkspaceBarActivity(needsYou: 1))
        #expect(titles(model)?.isEmpty == false)
    }

    @Test("The page in a window follows a pin, and survives a deleted task and a deleted workspace")
    func pageInAWindow() async throws {
        let context = try makeContext()
        let reports = Workspace(name: "Example reports", primaryPath: "")
        let site = Workspace(name: "Example site", primaryPath: "")
        context.insert(reports)
        context.insert(site)
        let kept = task("Kept", in: reports, context)
        let deleted = task("Deleted", .pendingUser, in: reports, context)
        _ = task("Goes with its workspace", in: site, context)
        try context.save()

        let model = WorkspaceBarActivityModel()
        let state = AllTasksPageState()
        let host = NSHostingView(rootView: WorkspaceShellDetail(
            header: AllTasksHeader(state: state, workspaces: [reports, site], ordered: { $0 }, onNewTask: { _ in }),
            trailing: EmptyView()
        ) {
            AllTasksPage(
                model: model, state: state, waitingText: [deleted.persistentModelID: "It asks for a name."],
                actions: AllTasksActions(openTask: { _ in }, openWorkspace: { _ in })
            )
            .equatable()
            .background { WorkspaceBarActivityFeed(model: model) }
        }.modelContext(context))
        host.frame = NSRect(x: 0, y: 0, width: 900, height: 500)
        let window = NSWindow(
            contentRect: NSRect(x: -10000, y: -10000, width: 900, height: 500),
            styleMask: [.borderless], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderBack(nil)
        defer {
            window.contentView = nil
            window.close()
        }
        func wait(until isReady: () -> Bool) async throws {
            for _ in 0..<600 where !isReady() {
                turnRunLoop()
                try await Task.sleep(nanoseconds: 5_000_000)
            }
            #expect(isReady())
        }
        func hasRow(_ title: String) -> Bool {
            model.allTasks?.sections.contains { $0.rows.contains { $0.title == title } } == true
        }

        try await wait { hasRow("Deleted") && hasRow("Goes with its workspace") }
        #expect(model.allTasks?.needsYouTaskIDs == [deleted.persistentModelID])
        // Not `TaskPinning`: the mirror it asks for cannot be written without a
        // folder, and it would wait on for the tests that count what waits.
        kept.isPinned = true
        try context.save()
        try await wait { model.allTasks?.sections.first { $0.group == .pinned }?.rows.map(\.title) == ["Kept"] }

        let id = deleted.persistentModelID
        context.delete(deleted)
        try context.save()
        #expect(model.task(id) == nil)
        // The row is still there: typing draws it once more.
        state.text = "e"
        try await wait { !hasRow("Deleted") }

        context.delete(site)
        try context.save()
        state.text = ""
        try await wait { !hasRow("Goes with its workspace") }
        #expect(hasRow("Kept"))
    }
}
