import Foundation
import SwiftData
import Testing
import ASTRAModels
@testable import ASTRA

@Suite("Persistent model liveness")
struct PersistentModelLivenessTests {
    @Test("A never-inserted model is live, a deleted one is not, saved or not")
    @MainActor
    func livenessTracksDeletionNotJustTheContext() throws {
        let container = try ModelContainer(
            for: ASTRASchema.current,
            migrationPlan: ASTRAMigrationPlan.self,
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
        )
        let context = container.mainContext

        let unmanaged = Workspace(name: "Unmanaged", primaryPath: "/tmp/liveness-unmanaged")
        #expect(unmanaged.isLive)

        let workspace = Workspace(name: "Managed", primaryPath: "/tmp/liveness-managed")
        context.insert(workspace)
        #expect(workspace.isLive)
        try context.save()
        #expect(workspace.isLive)

        context.delete(workspace)
        #expect(!workspace.isLive)
        try context.save()
        #expect(!workspace.isLive)
        withExtendedLifetime(container) {}
    }

    @Test("Effective workspace drops a deleted workspace instead of handing it to a view")
    @MainActor
    func effectiveWorkspaceDropsDeletedWorkspace() throws {
        let container = try ModelContainer(
            for: ASTRASchema.current,
            migrationPlan: ASTRAMigrationPlan.self,
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
        )
        let context = container.mainContext
        let workspace = Workspace(name: "Doomed", primaryPath: "/tmp/liveness-doomed")
        context.insert(workspace)
        try context.save()
        #expect(ContentSelectionResolver.effectiveWorkspace(selectedTask: nil, selectedWorkspace: workspace) === workspace)

        context.delete(workspace)
        try context.save()
        #expect(ContentSelectionResolver.effectiveWorkspace(selectedTask: nil, selectedWorkspace: workspace) == nil)
        withExtendedLifetime(container) {}
    }

    @Test("The workspace rail drops a deleted task before reading its outputs key")
    @MainActor
    func workspaceRailDropsDeletedTask() throws {
        let container = try ModelContainer(
            for: ASTRASchema.current,
            migrationPlan: ASTRAMigrationPlan.self,
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
        )
        let writer = ModelContext(container)
        writer.insert(AgentTask(title: "Draft", goal: "Start over"))
        try writer.save()
        // Fetched in another context, as the window holds it: nothing loaded yet.
        let context = container.mainContext
        let held = try #require(try context.fetch(FetchDescriptor<AgentTask>()).first)
        #expect(WorkspaceRightRailView.liveTask(held) === held)

        context.delete(held)
        try context.save()
        // Reading `held.status` here is a SwiftData fatal error, which killed
        // the app when "Start Over" deleted a draft the rail was showing.
        let task = WorkspaceRightRailView.liveTask(held)
        #expect(task == nil)
        let key = WorkspaceRailOutputPresentation.ReadKey(task: task, refreshTick: 0)
        #expect(key.status == nil)
        #expect(key.scope == nil)
        withExtendedLifetime(container) {}
    }
}
