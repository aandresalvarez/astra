import Foundation
import SwiftData
import Testing
import ASTRACore
import ASTRAModels
@testable import ASTRAPersistence
@testable import ASTRA

/// Never-inserted models that SwiftData relates to each other hold each
/// other: a projected plugin skill and its tool or account copy, a preview
/// task and its event or cloned skill. A production memory graph after 69 h
/// held thousands of such skills, tools and accounts with no context. Their
/// owner releases each graph once nothing reads it (`UnmanagedGraphRelease`).
///
/// The same holds for a temporary context that faults both directions of one
/// relationship pair: account deletion's saved-state check retained its own.
@MainActor
@Suite("Unmanaged graphs and temporary contexts are released", .serialized)
struct UnmanagedGraphReleaseTests {
    final class Weak {
        weak var value: AnyObject?
        init(_ value: AnyObject) { self.value = value }
    }

    private static func unmanaged(_ models: [any PersistentModel]) -> [Weak] {
        models.filter { $0.modelContext == nil }.map { Weak($0 as AnyObject) }
    }

    private static func drain() {
        for _ in 0..<3 { autoreleasepool { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) } }
    }

    private static func models(_ scope: TaskCapabilityPromptScope) -> [any PersistentModel] {
        (scope.behaviorSkills as [any PersistentModel]) + (scope.connectors as [any PersistentModel])
            + (scope.localTools as [any PersistentModel])
    }

    private static func graph(of skills: [Skill]) -> [any PersistentModel] {
        skills.flatMap { skill -> [any PersistentModel] in
            [skill as any PersistentModel] + (skill.connectors as [any PersistentModel]) + (skill.localTools as [any PersistentModel])
        }
    }

    // MARK: - Unmanaged graphs

    @Test("A launch copy's resolutions are released with the launch")
    func launchResolutionsAreReleased() throws {
        let fixture = try PluginMigrationFixture()
        try PluginActivationMigration.migrate(modelContext: fixture.context, packages: fixture.packages)
        let workspace = try fixture.workspace(fixture.aID)
        let source = AgentTask(title: "Launch", goal: "gcloud and jira", workspace: workspace)
        fixture.context.insert(source)
        try fixture.context.save()
        var tracked: [Weak] = []
        var projected = 0
        autoreleasepool {
            let owner = DetachedLaunchProjection(AgentTaskLaunchSnapshot(task: source), from: source)
            defer { withExtendedLifetime(owner) {} }
            let scope = TaskCapabilityResolutionSnapshot.capture(for: owner.task, providerLaunchContextText: "gcloud and jira")
            let resolved = Self.models(scope.fullInventory) + Self.models(scope.providerLaunch)
            projected = resolved.filter { $0.modelContext == nil }.count
            tracked = Self.unmanaged([owner.task as any PersistentModel] + resolved)
        }
        Self.drain()
        #expect(projected > 0, "The plugins project resources into the launch")
        let alive = tracked.filter { $0.value != nil }.count
        #expect(alive == 0, "\(alive) of \(tracked.count) launch models are still alive")
        #expect(!fixture.context.hasChanges)
    }

    @Test("A composer preview and what its resolution built are released with it, and stored rows are untouched")
    func composerPreviewIsReleased() throws {
        let fixture = try PluginMigrationFixture()
        let context = fixture.context
        try PluginActivationMigration.migrate(modelContext: context, packages: fixture.packages)
        let workspace = try fixture.workspace(fixture.aID)
        let authored = Skill(name: "Release notes", skillDescription: "Writes release notes", allowedTools: ["Read"])
        context.insert(authored)
        authored.workspace = workspace
        let tool = LocalTool(name: "notes-cli")
        context.insert(tool)
        tool.workspace = workspace
        tool.skill = authored
        try context.save()
        var tracked: [Weak] = []
        var projected = 0
        autoreleasepool {
            let preview = ComposerTaskProjection.detachedTask(title: "Preview", goal: "gcloud and jira", workspace: workspace,
                skills: [authored], inputs: [])
            preview.events = [TaskEvent(task: preview, type: TaskPolicyStore.selectedPolicyEventType, payload: "normal")]
            let scope = TaskCapabilityResolver(task: preview).activationScope(contextText: "gcloud and jira")
            let resolved = Self.models(scope)
            projected = resolved.filter { $0.modelContext == nil }.count
            tracked = Self.unmanaged([preview as any PersistentModel] + (preview.events as [any PersistentModel])
                + Self.graph(of: preview.skills) + resolved)
            #expect(UnmanagedResolutionGraphs.holdsNodes(ownedBy: preview))
            UnmanagedGraphRelease.release(preview)
            #expect(!UnmanagedResolutionGraphs.holdsNodes(ownedBy: preview))
        }
        Self.drain()
        #expect(projected > 0, "The resolution projects plugin resources")
        let alive = tracked.filter { $0.value != nil }.count
        #expect(alive == 0, "\(alive) of \(tracked.count) preview models are still alive")
        #expect(!context.hasChanges)
        #expect(authored.localTools.map(\.id) == [tool.id])
        #expect(tool.skill?.id == authored.id)
        #expect(!workspace.tasks.contains { $0.title == "Preview" })
    }

    @Test("Scoping a composer's skills still returns the caller's own rows")
    func composerScopedSkillsAreManaged() throws {
        let fixture = try PluginMigrationFixture()
        let context = fixture.context
        try PluginActivationMigration.migrate(modelContext: context, packages: fixture.packages)
        let workspace = try fixture.workspace(fixture.aID)
        let authored = Skill(name: "Release notes", skillDescription: "Writes release notes for a release", allowedTools: ["Read"])
        context.insert(authored)
        authored.workspace = workspace
        try context.save()
        let scoped = ComposerTaskProjection.scopedSkills([authored], forTaskText: "Write release notes for the release",
            inputs: [], workspace: workspace)
        #expect(scoped.allSatisfy { $0.modelContext != nil })
        #expect(scoped.contains { $0 === authored })
        #expect(!context.hasChanges)
    }

    // MARK: - Account deletion's saved state

    struct Store {
        let root: URL
        let workspaceID = UUID()
        let accountID = UUID()
        let ownedAccountID = UUID()
        let heldBindingID = UUID()
        let orphanBindingID = UUID()

        /// A shared account one workspace-less activation binds and an orphan
        /// binding names, and a workspace that owns another account.
        func seed(_ context: ModelContext) throws {
            let path = root.appendingPathComponent("workspace")
            try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
            let workspace = Workspace(name: "Accounts", primaryPath: path.path)
            workspace.id = workspaceID
            context.insert(workspace)
            let account = Connector(name: "Shared REDCap", serviceType: "redcap", baseURL: "https://redcap.example.test", authMethod: "api_key")
            account.id = accountID
            account.isGlobal = true
            context.insert(account)
            let owned = Connector(name: "Own Jira", serviceType: "jira", baseURL: "https://jira.example.test", authMethod: "basic")
            owned.id = ownedAccountID
            context.insert(owned)
            owned.workspace = workspace
            let activation = PluginActivation(pluginID: "synthetic-deletion-plugin", isEnabled: true, recordedVersion: "1.0.0")
            context.insert(activation)
            let held = AccountBinding(componentID: "connector:redcap:main", isDefault: true)
            held.id = heldBindingID
            context.insert(held)
            held.activation = activation
            held.account = account
            let orphan = AccountBinding(componentID: "connector:redcap:other", isDefault: false)
            orphan.id = orphanBindingID
            context.insert(orphan)
            orphan.account = account
            try context.save()
        }
    }

    /// `checksRelease`: a context left with unsaved edits is retained by
    /// them, which is not what the check is about.
    private func withStore(
        checksRelease: Bool = true,
        sourceLocation: SourceLocation = #_sourceLocation,
        _ body: (ModelContainer, Store) throws -> Void
    ) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("deletion-release-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("store.sqlite")
        let store = Store(root: root)
        try autoreleasepool {
            let seeding = try ModelContainer(for: ASTRASchema.current, migrationPlan: ASTRAMigrationPlan.self,
                configurations: ModelConfiguration(url: url))
            try store.seed(ModelContext(seeding))
        }
        weak var container: ModelContainer?
        try autoreleasepool {
            let live = try ModelContainer(for: ASTRASchema.current, migrationPlan: ASTRAMigrationPlan.self,
                configurations: ModelConfiguration(url: url))
            container = live
            live.mainContext.autosaveEnabled = false
            try body(live, store)
        }
        Self.drain()
        let alive = container != nil
        if checksRelease {
            #expect(!alive, "A temporary context the check made is still alive", sourceLocation: sourceLocation)
        }
    }

    private static func account(_ id: UUID, in context: ModelContext) throws -> Connector {
        try #require(try context.fetch(FetchDescriptor<Connector>(predicate: #Predicate { $0.id == id })).first)
    }

    @Test("Account deletion's check reads the saved bindings, an orphan's included, without retaining its reader")
    func deletionCheckReleasesItsReader() throws {
        try withStore { container, store in
            let context = container.mainContext
            let account = try Self.account(store.accountID, in: context)
            let current = try PluginAccountDeletionAdmission.currentWorkspaces(for: account, modelContext: context)
            #expect(current.map(\.id) == [store.workspaceID])
        }
    }

    @Test("A changed binding still stops the deletion, an orphan's included", arguments: [false, true])
    func changedBindingStopsDeletion(orphan: Bool) throws {
        try withStore(checksRelease: false) { container, store in
            let context = container.mainContext
            let account = try Self.account(store.accountID, in: context)
            let changedID = orphan ? store.orphanBindingID : store.heldBindingID
            let binding = try #require(account.accountBindings.first { $0.id == changedID })
            binding.alias = "Renamed"
            #expect(throws: PluginOperations.OperationError.workspaceChanged) {
                _ = try PluginAccountDeletionAdmission.currentWorkspaces(for: account, modelContext: context)
            }
        }
    }

    @Test("The workspaces using a saved account are found without reading its owner back")
    func savedAccountScopeReleasesItsReader() throws {
        try withStore { container, store in
            let expected = try PluginOperations.workspacesUsing(try Self.account(store.ownedAccountID, in: container.mainContext))
            let scope = ModelContext(container)
            scope.autosaveEnabled = false
            let workspaces = try scope.fetch(FetchDescriptor<Workspace>())
            let found = try PluginOperations.workspacesUsing(savedAccountID: store.ownedAccountID, among: workspaces, modelContext: scope)
            #expect(found.map(\.id) == [store.workspaceID])
            #expect(found.map(\.id) == expected.map(\.id))
        }
    }
}
