import Foundation
import SwiftData
import SwiftUI
import Testing
import ASTRACore
import ASTRAModels
@testable import ASTRA

@Suite("Workspace pages with the composer")
@MainActor
struct WorkspaceTasksPageTests {
    // MARK: The board

    @Test("The board gets every task but the drafts")
    func boardTasks() throws {
        let container = try ModelContainer(
            for: ASTRASchema.current,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        let statuses: [TaskStatus] = [
            .draft, .queued, .running, .pendingUser, .completed, .failed, .cancelled, .budgetExceeded
        ]
        let tasks = statuses.map { status in
            let task = AgentTask(title: status.rawValue, goal: "goal")
            container.mainContext.insert(task)
            task.status = status
            return task
        }
        #expect(WorkspaceTasksPageContent.boardTasks(tasks).map(\.status) == Array(statuses.dropFirst()))
    }

    @Test("A finished task with a message that waits is at work, and the others are not")
    func boardActivities() throws {
        let container = try ModelContainer(
            for: ASTRASchema.current,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        let context = container.mainContext
        let waiting = AgentTask(title: "waiting", goal: "goal")
        let finished = AgentTask(title: "finished", goal: "goal")
        for task in [waiting, finished] {
            context.insert(task)
            task.status = .completed
        }
        let request = TaskTurnRequest(task: waiting, messageEventID: UUID(), sequence: 1, state: .waitingForWorker)
        context.insert(request)

        let activities = WorkspaceTasksPageContent.activities(of: [waiting, finished], requests: [request])
        #expect(Set(activities.keys) == [waiting.persistentModelID])
        #expect(WorkspaceTasksPageContent.activities(of: [waiting, finished], requests: []).isEmpty)
    }

    // MARK: What the panel shows while it has no conversation

    @Test("Without a page the new-task panel keeps its hero")
    func heroIsTheDefault() {
        let layout = ChatPanelView().idleLayout
        #expect(layout.isHero)
        #expect(layout.above == nil)
        #expect(layout.below == nil)

        let workspace = Workspace(name: "Sample", primaryPath: "/tmp/sample")
        #expect(layout.prompt(for: workspace) == nil)
        #expect(layout.windowTitle(for: workspace, isDraft: false) == "New Task")
        #expect(layout.windowTitle(for: workspace, isDraft: true) == "Draft")
        #expect(layout.windowSubtitle(for: workspace) == "Sample")
        #expect(layout.windowSubtitle(for: nil) == "Astra")
    }

    @Test("On a page the composer and the window name the workspace")
    func pageNamesTheWorkspace() {
        let workspace = Workspace(name: "Sample", primaryPath: "/tmp/sample")
        let layout = ChatPanelIdleLayout.page(above: AnyView(EmptyView()))
        #expect(!layout.isHero)
        #expect(layout.above != nil)
        #expect(layout.below == nil)
        #expect(layout.prompt(for: workspace) == Text(verbatim: "New task in Sample…"))
        #expect(layout.windowTitle(for: workspace, isDraft: true) == "Sample")
        #expect(layout.windowSubtitle(for: workspace).isEmpty)
    }

    // MARK: When the composer starts empty

    @Test("A click on the tab of the page itself is a request, and a task that opens or closes is not")
    func requestsForTheSamePage() {
        let selection = SceneSelectionModel()
        let workspace = Workspace(name: "Sample", primaryPath: "/tmp/sample")
        selection.openSection(.overview, in: workspace)
        let first = selection.sectionRequest
        selection.openSection(.overview)
        #expect(selection.workspaceSection == .overview)
        #expect(selection.sectionRequest > first)

        let second = selection.sectionRequest
        selection.openTask(AgentTask(title: "Sample", goal: "goal", workspace: workspace))
        selection.openTask(nil)
        #expect(selection.workspaceSection == .tasks)
        #expect(selection.sectionRequest == second)
    }

    @Test("A click on the page's own tab closes a conversation, and a half-written reply comes back")
    func ownTabClosesAConversation() {
        let workspace = UUID()
        let drafts = WorkspaceComposerDraftStore()
        var session = WorkspaceComposerSession()
        let before = session.composerIdentity(in: workspace)
        session.conversationChanged(isActive: true)
        drafts.keep(WorkspaceComposerDraft(text: "One more thing"), for: workspace)

        session.pageRequested()
        #expect(session.composerIdentity(in: workspace) != before)
        #expect(!session.hasConversation)
        #expect(drafts.draft(for: workspace)?.text == "One more thing")
    }

    @Test("A typed text stays when the person asks for a page")
    func pageRequestKeepsTheComposer() {
        let workspace = UUID()
        var session = WorkspaceComposerSession()
        let before = session.composerIdentity(in: workspace)
        session.pageRequested()
        #expect(session.composerIdentity(in: workspace) == before)
    }

    @Test("A conversation closes when the person asks for a page, once")
    func pageRequestClosesAConversation() {
        let workspace = UUID()
        var session = WorkspaceComposerSession()
        let before = session.composerIdentity(in: workspace)
        session.conversationChanged(isActive: true)
        #expect(session.composerIdentity(in: workspace) == before)

        session.pageRequested()
        let after = session.composerIdentity(in: workspace)
        #expect(after != before)
        session.pageRequested()
        #expect(session.composerIdentity(in: workspace) == after)
    }

    @Test("A conversation that ended does not close the composer later")
    func endedConversationKeepsTheComposer() {
        let workspace = UUID()
        var session = WorkspaceComposerSession()
        let before = session.composerIdentity(in: workspace)
        session.conversationChanged(isActive: true)
        session.conversationChanged(isActive: false)
        session.pageRequested()
        #expect(session.composerIdentity(in: workspace) == before)
    }

    @Test("Another workspace has a composer of its own")
    func workspacesDoNotShareAComposer() {
        var session = WorkspaceComposerSession()
        #expect(session.composerIdentity(in: UUID()) != session.composerIdentity(in: UUID()))

        session.conversationChanged(isActive: true)
        session.workspaceChanged()
        #expect(!session.hasConversation)
    }
}
