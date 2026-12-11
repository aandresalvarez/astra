import Foundation
import SwiftData
import ASTRACore
import ASTRAModels
import ASTRAPersistence

/// Resolves the mirror scope of workspace/account changes. New mutations
/// use that scope before saving through `PluginStateCommit`; legacy resource
/// editors still call `exportAfterSave` until their save boundary is migrated.
/// Shared accounts include every workspace carrying them through a binding,
/// a shared list or a skill, rather than only the clicked workspace.
@MainActor
enum PluginStateMirrors {
    /// `affectedWorkspaces(workspace: account.workspace, accounts: [account])`
    /// for a row of a temporary context, the saved state: the owner is found
    /// among the stored workspaces by their `connectors`, never by reading
    /// `account.workspace`. The scope reads those lists, and faulting both
    /// directions retains the context and every row it read for good.
    static func affectedWorkspaces(ofStored account: Connector, modelContext: ModelContext) throws -> [Workspace] {
        let stored = try modelContext.fetch(FetchDescriptor<Workspace>())
        let id = account.persistentModelID
        let owner = stored.first { $0.connectors.contains { $0.persistentModelID == id } }
        return try affectedWorkspaces(workspace: owner, accounts: [account], modelContext: modelContext,
            fetchWorkspaces: { stored })
    }

    static func affectedWorkspaces(
        workspace: Workspace?, accounts: [Connector] = [], modelContext: ModelContext,
        fetchWorkspaces: (() throws -> [Workspace])? = nil
    ) throws -> [Workspace] {
        let stored = accounts.isEmpty ? [] : try (fetchWorkspaces ?? { try modelContext.fetch(FetchDescriptor<Workspace>()) })()
        let mirroring = try WorkspaceConfigManager.workspacesMirroring(
            accountIDs: Set(accounts.map(\.id)), among: stored, modelContext: modelContext)
        var seen = Set<UUID>()
        return ((workspace.map { [$0] } ?? []) + mirroring).filter { seen.insert($0.id).inserted }
    }

    /// Asks for the mirrors a saved change to `workspace`'s plugin state and
    /// to `accounts` left stale. False when the scope couldn't be read, so no
    /// mirror was asked for, or when `export` reports one it couldn't write.
    ///
    /// By default each mirror is a saved-state export
    /// (`WorkspacePersistenceCoordinator.scheduleSavedMirrorExport`): it reads
    /// the store with its own context, writes off the main actor and is
    /// drained at quit like every other pending export. Nothing here gates a
    /// later step on the mirror. Rewriting them in place instead
    /// (`exportMirrorsNow`) serialized every task of every affected workspace
    /// on the main actor, one workspace after another: closing a connector
    /// editor froze the app for 4.6 s in 0.1.32.
    @discardableResult
    static func exportAfterSave(
        workspace: Workspace?,
        accounts: [Connector] = [],
        modelContext: ModelContext,
        export: ((Workspace) -> Bool)? = nil,
        fetchWorkspaces: (() throws -> [Workspace])? = nil
    ) -> Bool {
        guard let mirrored = try? affectedWorkspaces(workspace: workspace, accounts: accounts,
            modelContext: modelContext, fetchWorkspaces: fetchWorkspaces) else { return false }
        let export: (Workspace) -> Bool = export ?? { affected in
            guard !WorkspacePersistenceCoordinator.shouldSkipAutoExport() else { return true }
            // No mirror folder, no mirror to refresh: a request for one would
            // stay pending until quit. As `exportMirrorNow` did, an unset
            // folder counts as done and a missing one as not written.
            let target = WorkspaceConfigManager.autoExportTarget(for: affected.primaryPath)
            guard target.url != nil else {
                guard target.reason != "primary_path_empty" else { return true }
                AuditLoggingSeam.required.audit(.workspaceExported, category: "Persistence", fields: [
                    "result": "mirror_target_unavailable", "reason": target.reason,
                    "workspace_id": affected.id.uuidString
                ], level: .warning)
                return false
            }
            WorkspacePersistenceCoordinator.scheduleSavedMirrorExport(workspace: affected, modelContext: modelContext)
            return true
        }
        var seen = Set<UUID>()
        return mirrored.filter { seen.insert($0.id).inserted }.reduce(true) { export($1) && $0 }
    }
}
