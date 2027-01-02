import Foundation
import SwiftData
import Testing
import ASTRAModels
import ASTRAPersistence
@testable import ASTRA

/// A task that stopped for a capability needs the person, in every list.
@Suite("Capability stop in the lists")
@MainActor
struct CapabilityStopStateTests {
    private let container: ModelContainer
    private let workspace = Workspace(name: "Example reports", primaryPath: "")
    private var context: ModelContext { container.mainContext }

    init() throws {
        container = try ModelContainer(
            for: ASTRASchema.current, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        container.mainContext.insert(workspace)
    }

    private func task(_ status: TaskStatus = .failed, done: Bool = false, unread: Bool = false) -> AgentTask {
        let task = AgentTask(title: "Example task", goal: "example", workspace: workspace)
        context.insert(task)
        task.status = status
        task.isDone = done
        task.unreadAt = unread ? Date() : nil
        return task
    }

    private func stops(_ tasks: AgentTask...) -> [PersistentIdentifier: CapabilityStop] {
        let stop = CapabilityStopFixture.signIn(at: Date(), workspace: workspace.id)
        return Dictionary(uniqueKeysWithValues: tasks.map { ($0.persistentModelID, stop) })
    }

    @Test("The bar counts it once, as something to do and not as a new result")
    func bar() {
        let blocked = task(unread: true)
        let failed = task(unread: true)
        let counts = WorkspaceBarActivity.counts(tasks: [blocked, failed], activities: [:], stops: stops(blocked))
        #expect(counts.byWorkspace[workspace.id] == WorkspaceBarActivity(needsYou: 1, unread: 1))
        #expect(counts.total == WorkspaceBarActivity(needsYou: 1, unread: 1))
    }

    @Test("Once it runs, or is closed, it is not something to do", arguments: [TaskStatus.running, .queued, .completed])
    func notBlockedAnyMore(status: TaskStatus) {
        // The answer of the reader can be a moment older than the task.
        let resumed = task(status)
        let closed = task(done: true)
        let counts = WorkspaceBarActivity.counts(
            tasks: [resumed, closed], activities: [:], stops: stops(resumed, closed))
        #expect((counts.byWorkspace[workspace.id] ?? WorkspaceBarActivity()).needsYou == 0)
    }

    @Test("All tasks shows it with the ones that need the person, and says why")
    func allTasks() throws {
        let blocked = task()
        let failed = task()
        let content = AllTasksContent(tasks: [blocked, failed], activities: [:], stops: stops(blocked))
        let section = try #require(content.sections.first { $0.group == .needsYou })
        #expect(section.rows.map(\.id) == [blocked.persistentModelID])
        #expect(section.rows.first?.decision == "Google Cloud needs you to sign in.")
        #expect(section.rows.first?.stop?.stateText == "Needs sign-in")
    }

    @Test("The header says what the task needs, and Failed for every other failure")
    func header() {
        let stop = CapabilityStopFixture.signIn(at: Date(), workspace: workspace.id)
        let state = WorkspaceHeaderTaskState.resolve(status: .failed, isDone: false, stop: stop)
        #expect(state.title == "Needs sign-in")
        #expect(state.needsPerson)
        #expect(WorkspaceHeaderTaskState.resolve(status: .failed, isDone: false).title != "Needs sign-in")
        #expect(WorkspaceHeaderTaskState.resolve(status: .running, isDone: false, stop: stop).title != "Needs sign-in")
        #expect(WorkspaceHeaderTaskState.resolve(status: .failed, isDone: true, stop: stop).title == "Closed")

        var repaired = stop
        repaired.isRepaired = true
        #expect(WorkspaceHeaderTaskState.resolve(status: .failed, isDone: false, stop: repaired).title == "Ready to resume")
    }

    @Test("The page with something broken has a mark, on the tab and in the list")
    func pages() {
        var model = WorkspaceHeaderModel(workspaceID: UUID(), workspaceName: "Example reports")
        model.sections = WorkspaceSection.visible(hasApps: false)
        #expect(model.pickerItems.allSatisfy { !$0.isBroken })
        model.brokenSections = [.capabilities]
        #expect(model.pickerItems.filter(\.isBroken).map(\.section) == [.capabilities])
    }

    @Test("The Overview shows it first, whatever happened last")
    func overview() throws {
        let blocked = task(unread: true)
        blocked.updatedAt = Date(timeIntervalSinceNow: -30 * 86_400)
        let closed = task(done: true)
        let finished = task(.completed)
        let stops = stops(blocked, closed, finished)
        let latest = WorkspaceOverviewLatestTasks(tasks: [finished, closed, blocked], stops: stops)
        let first = try #require(latest.rows.first)
        #expect(first.id == blocked.id)
        #expect(first.state.title == "Needs sign-in")
        #expect(!first.isUnread)
        #expect(latest.rows.dropFirst().allSatisfy { $0.state.title != "Needs sign-in" })
        #expect(WorkspaceOverviewLatestTasks(tasks: [finished, closed, blocked]).rows.first?.id != blocked.id)
    }

    @Test("The board keeps it at the top of Review, however old it is, and the card says what it needs")
    func board() {
        let blocked = task()
        blocked.createdAt = Date(timeIntervalSinceNow: -31 * 86_400)
        blocked.updatedAt = Date(timeIntervalSinceNow: -30 * 86_400)
        let result = task(.completed, unread: true)
        let content = KanbanPageContent(
            tasks: [result, blocked], context: .init(asking: [blocked.persistentModelID]))
        #expect(content[.review].tasks.map(\.id) == [blocked.id, result.id])
        #expect(content[.review].older.isEmpty)
        #expect(KanbanPageContent(tasks: [result, blocked])[.review].older.map(\.id) == [blocked.id])

        let stop = stops(blocked)[blocked.persistentModelID]
        #expect(KanbanPageCardLine(task: blocked, category: .review, stop: stop).state?.title == "Needs sign-in")
        #expect(KanbanPageCardLine(task: blocked, category: .review).state?.title != "Needs sign-in")
    }

    @Test("The model reads why tasks failed, and a refresh shows it")
    func model() async throws {
        let blocked = task()
        let request = TaskTurnRequest(task: blocked, messageEventID: UUID(), sequence: 1, state: .failed)
        request.terminalReason = CapabilityStopReason.connectionCheckFailed.rawValue
        request.terminalAt = Date()
        context.insert(request)
        try context.save()

        let model = WorkspaceBarActivityModel()
        let stops = CapabilityStops(attempts: 2, pause: .milliseconds(1))
        model.stops = stops
        model.taskStore.loadIfNeeded(context: context)
        for _ in 0..<2_000 where model.taskStore.tasks.isEmpty { try await Task.sleep(for: .milliseconds(2)) }
        model.refresh(requests: [])
        await stops.waitUntilRead()
        model.refresh(requests: [])
        #expect(model.byWorkspace[workspace.id]?.needsYou == 1)
        #expect(model.pickerEntries(in: workspace, requests: []).map(\.group) == [.needsInput])

        blocked.isDone = true
        model.refresh(requests: [])
        #expect(model.byWorkspace[workspace.id]?.needsYou ?? 0 == 0)
        #expect(stops.byTask.isEmpty)
    }
}
