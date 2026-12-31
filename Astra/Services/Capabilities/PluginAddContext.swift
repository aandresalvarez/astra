import Foundation
import SwiftData
import ASTRAModels

/// Add owns its save. An unrelated task's pending events or editor draft must
/// neither block it nor be committed or rolled back by it.
@MainActor
enum PluginAddContext {
    static func perform<Result>(workspace: Workspace, context: ModelContext,
        _ body: (Workspace, ModelContext) throws -> Result) throws -> Result {
        guard context.hasChanges else { return try body(workspace, context) }
        // Onboarding has no saved workspace to refetch. The installer's existing
        // guard permits only that new workspace and rejects unrelated edits.
        if context.insertedModelsArray.contains(where: { ($0 as? Workspace) === workspace }) {
            return try body(workspace, context)
        }
        guard workspace.modelContext === context, !workspace.isDeleted else {
            throw PluginOperations.OperationError.workspaceChanged
        }
        // Never silently substitute saved plugin/account edits for what the
        // person sees. Task/run/event changes and workspace metadata are separate.
        let pending = context.insertedModelsArray + context.changedModelsArray + context.deletedModelsArray
        guard !pending.contains(where: isPluginEdit) else { throw PluginOperations.OperationError.pendingEdits }
        for edited in pending.compactMap({ $0 as? Workspace }) {
            try PluginActivationAdmission.requireCurrent(in: edited, modelContext: context)
        }
        try PluginActivationAdmission.requireCurrent(in: workspace, modelContext: context)
        let owned = ModelContext(context.container)
        owned.autosaveEnabled = false
        let id = workspace.id
        var query = FetchDescriptor<Workspace>(predicate: #Predicate { $0.id == id })
        query.fetchLimit = 2
        let matches = try owned.fetch(query)
        guard matches.count == 1, let saved = matches.first,
              saved.primaryPath == workspace.primaryPath else {
            throw PluginOperations.OperationError.workspaceChanged
        }
        let before = try graph(in: owned)
        do {
            let result = try body(saved, owned)
            try refreshCommittedGraph(before: before, into: context)
            return result
        } catch {
            // A mirror error may follow a durable commit. Refresh only saved
            // state, so a retry cannot restore the previous credential owner.
            try? refreshCommittedGraph(before: before, into: context)
            throw error
        }
    }

    /// The same for an edit of one account, which no single workspace owns.
    static func perform<Result>(account id: UUID, context: ModelContext,
        _ body: (Connector, ModelContext) throws -> Result) throws -> Result {
        var query = FetchDescriptor<Connector>(predicate: #Predicate { $0.id == id })
        query.fetchLimit = 2
        guard context.hasChanges else {
            let rows = try context.fetch(query)
            guard rows.count == 1, let account = rows.first, !account.isDeleted else { throw CapabilityConnectionError.gone }
            return try body(account, context)
        }
        let pending = context.insertedModelsArray + context.changedModelsArray + context.deletedModelsArray
        guard !pending.contains(where: isPluginEdit) else { throw PluginOperations.OperationError.pendingEdits }
        let owned = ModelContext(context.container)
        owned.autosaveEnabled = false
        let rows = try owned.fetch(query)
        guard rows.count == 1, let account = rows.first else { throw CapabilityConnectionError.gone }
        let before = try graph(in: owned)
        // A fetch merges what was saved into the row the window shows. The
        // activations of the workspaces change only when the account goes.
        func refresh() throws {
            try refreshCommittedGraph(before: before, into: context)
            _ = try context.fetch(FetchDescriptor<Connector>())
        }
        do {
            let result = try body(account, owned)
            try refresh()
            return result
        } catch {
            try? refresh()
            throw error
        }
    }

    private struct SavedState: Equatable {
        let activation: WorkspaceCapabilityActivation.Snapshot
        /// An account shared to turn it on elsewhere leaves its workspace's
        /// own list, which no activation records.
        let connectorIDs: Set<UUID>
    }

    private static func graph(in context: ModelContext) throws -> [UUID: SavedState] {
        Dictionary(try context.fetch(FetchDescriptor<Workspace>()).map {
            ($0.id, SavedState(activation: WorkspaceCapabilityActivation.snapshot($0), connectorIDs: Set($0.connectors.map(\.id))))
        }, uniquingKeysWith: { first, _ in first })
    }

    private static func refreshCommittedGraph(before: [UUID: SavedState], into context: ModelContext) throws {
        let saved = ModelContext(context.container)
        saved.autosaveEnabled = false
        let after = try graph(in: saved)
        let changed = try saved.fetch(FetchDescriptor<Workspace>()).filter { before[$0.id] != after[$0.id] }
        guard !changed.isEmpty else { return }
        let dirtyIDs = Set(context.changedModelsArray.compactMap { ($0 as? Workspace)?.id })
        let visible = try context.fetch(FetchDescriptor<Workspace>())
        // Refetching clean records merges their saved attributes. A dirty
        // workspace deliberately retains its own draft, including relationships;
        // refresh only its plugin relationships and capability-owned fields.
        let activations = try context.fetch(FetchDescriptor<PluginActivation>())
        let accounts = try context.fetch(FetchDescriptor<Connector>())
        let templates = try context.fetch(FetchDescriptor<TaskTemplate>())
        _ = try context.fetch(FetchDescriptor<TaskSchedule>())
        for stored in changed {
            guard let workspace = visible.first(where: { $0.id == stored.id }) else { continue }
            let draftDate = workspace.updatedAt
            let enabled = activations.filter { $0.workspace?.id == workspace.id }
            if workspace.pluginActivations.map(\.id) != enabled.map(\.id) { workspace.pluginActivations = enabled }
            let connectors = accounts.filter { $0.workspace?.id == workspace.id }
            if Set(workspace.connectors.map(\.id)) != Set(connectors.map(\.id)) { workspace.connectors = connectors }
            let ownedTemplates = templates.filter { $0.workspace?.id == workspace.id }
            if Set(workspace.templates.map(\.id)) != Set(ownedTemplates.map(\.id)) { workspace.templates = ownedTemplates }
            WorkspaceCapabilityActivation.restore(WorkspaceCapabilityActivation.snapshot(stored), to: workspace)
            if dirtyIDs.contains(workspace.id), workspace.updatedAt != draftDate { workspace.updatedAt = draftDate }
        }
    }

    private static func isPluginEdit(_ model: any PersistentModel) -> Bool {
        model is Connector || model is PluginActivation || model is AccountBinding
            || model is Skill || model is LocalTool || model is TaskTemplate || model is TaskSchedule
    }
}
