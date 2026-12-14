import Foundation
import SwiftData
import Testing
import ASTRACore
import ASTRAModels
@testable import ASTRAPersistence
@testable import ASTRA

/// A temporary `ModelContext` on the app's container that faults both
/// directions of one relationship pair (`workspace.connectors` and then
/// `connector.workspace`, say) is never released: each row's metadata holds
/// the context, and the rows hold each other. The context then keeps its
/// container and every row it read alive for the rest of the process. A
/// production memory graph after 69 h held nine such contexts on its one
/// container, each with up to a whole workspace's tasks, runs and history.
///
/// Each check below runs one read on a fresh context of its own container,
/// drops every reference and asserts the container went away: a context that
/// is still alive keeps its container, so the container is the one weak
/// reference that answers for every context the read made internally.
/// Seeding sets both sides of every relationship, so it uses a separate
/// container on the same store file, which is never checked.
@MainActor
@Suite("Temporary model contexts are released", .serialized)
struct TemporaryModelContextReleaseTests {
    @Test("The mirror export of a workspace leaves its reader context free")
    func mirrorExport() throws {
        try expectReleased { context, fixture in
            let workspace = try fixture.workspace(in: context)
            let config = try #require(WorkspaceConfigManager.export(workspace: workspace, modelContext: context))
            // The attachments are still resolved through their owner.
            let skill = try #require(config.skills.first { $0.id == fixture.skillID.uuidString })
            #expect(Set(skill.connectorIDs ?? []) == [fixture.attachedAccountID.uuidString])
            // The other workspace's tool stays out; a tool nobody owns stays in.
            #expect(Set(skill.localToolIDs ?? []) == [fixture.toolID.uuidString, fixture.unownedToolID.uuidString])
            #expect(config.installedPlugins?.first?.id == fixture.pluginID)
        }
    }

    @Test("Exporting every workspace in one context, as credential recovery does, leaves it free")
    func everyWorkspaceExportedInOneContext() throws {
        try expectReleased { context, _ in
            for workspace in try context.fetch(FetchDescriptor<Workspace>()) {
                #expect(WorkspaceConfigManager.export(workspace: workspace, modelContext: context) != nil)
            }
        }
    }

    @Test("Credential-evidence admission reads its activations through their workspace")
    func credentialEvidenceAdmission() throws {
        try expectReleased { context, fixture in
            let workspace = try fixture.workspace(in: context)
            #expect(PluginCredentialEvidenceUpgrade.requiresAdmission(workspace: workspace))
            try PluginCredentialEvidenceUpgrade.admit(workspace: workspace, context: context, load: { _ in nil })
            #expect(!PluginCredentialEvidenceUpgrade.requiresAdmission(workspace: workspace))
        }
    }

    @Test("An account's mirror scope from saved rows leaves its fresh context free")
    func accountWorkspaceScope() throws {
        try expectReleased(on: .main) { context, fixture in
            for id in [fixture.attachedAccountID, fixture.boundAccountID] {
                let account = try fixture.account(id, in: context)
                let scope = try ConnectorCredentialEditor.workspaceScope(of: account, modelContext: context)
                #expect(scope == [fixture.workspaceID])
            }
        }
    }

    @Test("Workspaces mirroring a plugin's account are found without its owner read back")
    func workspacesMirroringAccount() throws {
        try expectReleased { context, fixture in
            let mirroring = try WorkspaceConfigManager.workspacesMirroring(accountIDs: [fixture.boundAccountID],
                among: try context.fetch(FetchDescriptor<Workspace>()), modelContext: context)
            #expect(mirroring.map(\.id) == [fixture.workspaceID])
        }
    }

    @Test("A plugin admission check per workspace leaves each saved context free")
    func pluginActivationAdmission() throws {
        try expectReleased(on: .main) { context, fixture in
            for workspace in try context.fetch(FetchDescriptor<Workspace>()) {
                try PluginActivationAdmission.requireCurrent(in: workspace, modelContext: context)
            }
            let snapshot = WorkspaceCapabilityActivation.snapshot(try fixture.workspace(in: context))
            #expect(snapshot.activations.map(\.workspaceID) == [fixture.workspaceID])
        }
    }

    @Test("A plugin's removal scope leaves its saved context free")
    func pluginRemovalScope() throws {
        try expectReleased(on: .main) { context, fixture in
            let scope = try PluginRemovalScope.capture(pluginID: fixture.pluginID, modelContext: context)
            #expect(scope.workspaces.map(\.id) == [fixture.workspaceID])
        }
    }

    // MARK: - Fixture

    struct Fixture {
        let root: URL
        let workspaceID = UUID()
        let otherWorkspaceID = UUID()
        let skillID = UUID()
        let attachedAccountID = UUID()
        let boundAccountID = UUID()
        let toolID = UUID()
        let crossWorkspaceToolID = UUID()
        let unownedToolID = UUID()
        let pluginID = "synthetic-release-plugin"

        func workspace(in context: ModelContext) throws -> Workspace {
            let id = workspaceID
            return try #require(try context.fetch(FetchDescriptor<Workspace>(predicate: #Predicate { $0.id == id })).first)
        }

        func account(_ id: UUID, in context: ModelContext) throws -> Connector {
            try #require(try context.fetch(FetchDescriptor<Connector>(predicate: #Predicate { $0.id == id })).first)
        }

        /// A workspace whose own skill has one of the workspace's accounts and
        /// tools attached, plus a tool the second workspace owns and one no
        /// workspace owns, a plugin activation binding another account, and
        /// tasks with runs, history and files, beside a second workspace.
        func seed(_ context: ModelContext) throws {
            let path = root.appendingPathComponent("workspace")
            let otherPath = root.appendingPathComponent("other")
            for folder in [path, otherPath] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
            let workspace = Workspace(name: "Release", primaryPath: path.path)
            workspace.id = workspaceID
            context.insert(workspace)
            let other = Workspace(name: "Other", primaryPath: otherPath.path)
            other.id = otherWorkspaceID
            context.insert(other)
            let skill = Skill(name: "Synthetic skill")
            skill.id = skillID
            context.insert(skill)
            skill.workspace = workspace
            let attached = Connector(name: "Synthetic Jira", serviceType: "jira", baseURL: "https://jira.example.test", authMethod: "basic")
            attached.id = attachedAccountID
            context.insert(attached)
            attached.workspace = workspace
            attached.skill = skill
            let bound = Connector(name: "Synthetic REDCap", serviceType: "redcap", baseURL: "https://redcap.example.test", authMethod: "api_key")
            bound.id = boundAccountID
            context.insert(bound)
            bound.workspace = workspace
            let tool = LocalTool(name: "synthetic-tool")
            tool.id = toolID
            context.insert(tool)
            tool.workspace = workspace
            tool.skill = skill
            // Exporting both workspaces in one context reads the second
            // workspace's `localTools`, so this tool's owner must never be
            // read back through `tool.workspace` while resolving the skill.
            let crossWorkspaceTool = LocalTool(name: "synthetic-other-tool")
            crossWorkspaceTool.id = crossWorkspaceToolID
            context.insert(crossWorkspaceTool)
            crossWorkspaceTool.workspace = other
            crossWorkspaceTool.skill = skill
            let unownedTool = LocalTool(name: "synthetic-unowned-tool")
            unownedTool.id = unownedToolID
            context.insert(unownedTool)
            unownedTool.skill = skill
            for index in 0..<3 {
                let task = AgentTask(title: "Synthetic task \(index)", goal: "Release", workspace: workspace)
                context.insert(task)
                task.skills = [skill]
                context.insert(TaskRun(task: task))
                context.insert(TaskEvent(task: task, type: "user.message", payload: "Synthetic history"))
                context.insert(Artifact(task: task, type: "file", path: path.appendingPathComponent("out-\(index).md").path))
            }
            context.insert(AgentTask(title: "Other task", goal: "Release", workspace: other))
            let activation = PluginActivation(pluginID: pluginID, isEnabled: true, recordedVersion: "1.0.0")
            context.insert(activation)
            activation.workspace = workspace
            WorkspaceCapabilityActivation.setKnownComponents(["connector:redcap:main"], on: activation)
            let binding = AccountBinding(componentID: "connector:redcap:main", isDefault: true)
            context.insert(binding)
            binding.activation = activation
            binding.account = bound
            try context.save()
        }
    }

    /// Where the read runs: on a temporary context of its own, as the
    /// recovery and export passes do, or on the container's main context, as
    /// an editor's check does. The main context holds its container weakly,
    /// so whatever that editor context itself caches never keeps the
    /// container; only the temporary contexts the read made can.
    enum Caller { case temporary, main }

    private func expectReleased(
        on callerKind: Caller = .temporary,
        sourceLocation: SourceLocation = #_sourceLocation,
        _ read: (ModelContext, Fixture) throws -> Void
    ) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("context-release-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = root.appendingPathComponent("store.sqlite")
        let fixture = Fixture(root: root)
        try autoreleasepool {
            let seeding = try ModelContainer(for: ASTRASchema.current, migrationPlan: ASTRAMigrationPlan.self,
                configurations: ModelConfiguration(url: store))
            try fixture.seed(ModelContext(seeding))
        }
        weak var container: ModelContainer?
        weak var caller: ModelContext?
        try autoreleasepool {
            let live = try ModelContainer(for: ASTRASchema.current, migrationPlan: ASTRAMigrationPlan.self,
                configurations: ModelConfiguration(url: store))
            container = live
            let context = callerKind == .main ? live.mainContext : ModelContext(live)
            context.autosaveEnabled = false
            if callerKind == .temporary { caller = context }
            try read(context, fixture)
        }
        for _ in 0..<3 { autoreleasepool { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) } }
        // Plain flags: a failure must not reflect, and so retain, the graph.
        let callerAlive = caller != nil
        let containerAlive = container != nil
        #expect(!callerAlive, "The temporary context the read ran on is still alive", sourceLocation: sourceLocation)
        #expect(!containerAlive, "A context the read made is still alive", sourceLocation: sourceLocation)
    }
}
