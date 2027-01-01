import SwiftData
import Testing
import ASTRAModels
import ASTRAPersistence
@testable import ASTRA

@Suite("Rail environment context")
@MainActor
struct WorkspaceRailEnvironmentContextTests {
    @Test("Environment signatures distinguish imported owners and workspace folder edits")
    func contextIdentity() throws {
        let container = try ModelContainer(for: ASTRASchema.current, migrationPlan: ASTRAMigrationPlan.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let workspace = Workspace(name: "Context", primaryPath: "/tmp/root")
        let original = AgentTask(title: "A", goal: "A", workspace: workspace)
        let copy = AgentTask(title: "B", goal: "B", workspace: workspace)
        copy.id = original.id
        container.mainContext.insert(workspace); container.mainContext.insert(original); container.mainContext.insert(copy)
        try container.mainContext.save()
        let before = WorkspaceRailEnvironmentLifecycle.RepositoryContext(workspace: workspace, task: original)
        #expect(before != .init(workspace: workspace, task: copy))
        workspace.additionalPaths = ["/tmp/new"]
        #expect(before != .init(workspace: workspace, task: original))
    }
}
