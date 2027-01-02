import Foundation
import SwiftData
import ASTRACore
import ASTRAModels
import ASTRAPersistence

/// One switch per connection, and a connection's own fields. Every change is
/// one save with its receipt and its mirrors, like the rest of
/// `PluginOperations`; one that fails leaves the workspace, the account and
/// the workspace that owned the account as they were.
extension PluginOperations {
    /// The saved account `id`, in the caller's context.
    static func account(_ id: UUID, in modelContext: ModelContext) throws -> Connector {
        var query = FetchDescriptor<Connector>(predicate: #Predicate { $0.id == id })
        query.fetchLimit = 2
        let rows = try modelContext.fetch(query)
        guard rows.count == 1, let account = rows.first, !account.isDeleted else { throw CapabilityConnectionError.gone }
        return account
    }

    /// The component of `package` that `account` serves: the one it was made
    /// for, or the one a workspace already uses it for. Never one that only
    /// looks alike: a connection does not change capability by its service.
    static func componentID(of account: Connector, in package: PluginPackage) -> String? {
        let declared = Set(package.connectors.map { CapabilityResourceOrigin.componentID(for: $0) })
        if account.originPackageID == package.id, let origin = account.originComponentID {
            if declared.contains(origin) { return origin }
            let successor = package.connectors.first { CapabilityResourceOrigin.replacedComponentIDs(for: $0).contains(origin) }
            if let successor { return CapabilityResourceOrigin.componentID(for: successor) }
        }
        return account.accountBindings.first {
            !$0.isDeleted && $0.activation?.pluginID == package.id && declared.contains($0.componentID)
        }?.componentID
    }

    // MARK: - The switch

    /// Switches a connection on in a workspace that has its capability on.
    /// (Off, the capability is added: `turningOn`.)
    static func turnOnConnection(
        _ id: UUID, of package: PluginPackage, in workspace: Workspace, modelContext: ModelContext,
        rewriteMirror: ((Workspace) -> Bool)? = nil,
        persist: @MainActor (Workspace, ModelContext) throws -> Void = persistAndExport
    ) throws {
        guard !modelContext.hasChanges else { throw OperationError.pendingEdits }
        try PluginActivationAdmission.requireCurrent(in: workspace, modelContext: modelContext)
        guard let activation = WorkspaceCapabilityActivation.activation(for: package.id, in: workspace), activation.isEnabled else {
            throw OperationError.notAdded(pluginID: package.id)
        }
        guard !PluginRuntimeProjection.awaitsUpdate(activation, to: package) else { throw CapabilityConnectionError.updateFirst }
        let account = try account(id, in: modelContext)
        guard let componentID = componentID(of: account, in: package) else { throw CapabilityConnectionError.notOfThisCapability }
        let snapshot = WorkspaceCapabilityActivation.snapshot(workspace)
        let restoreOwner = try join(account, componentID: componentID, activation: activation, in: workspace, modelContext: modelContext)
        workspace.updatedAt = Date()
        try saveConnections(workspace, restoring: snapshot, accounts: [account], package: package, modelContext: modelContext,
            rewriteMirror: rewriteMirror, persist: persist, restore: restoreOwner)
    }

    /// What an Add does when a person turns on ONE connection of a capability
    /// that is off: that one is on, and the others it kept here stay off.
    static func turningOn(_ id: UUID, of package: PluginPackage) -> CapabilityInstaller.ConnectionChoice {
        let undo = ConnectionUndo()
        return .init(apply: { activation, workspace, modelContext in
            let account = try account(id, in: modelContext)
            guard let componentID = componentID(of: account, in: package) else { throw CapabilityConnectionError.notOfThisCapability }
            let onAlready = onWithout(activation, in: workspace)
            undo.restore = try join(account, componentID: componentID, activation: activation, in: workspace, modelContext: modelContext)
            switchOffOthers(than: id, on: activation, onAlready: onAlready)
            return [account]
        }, restore: { undo.restore() })
    }

    /// Switches a connection off in `workspace`: whatever plugin binds it
    /// there, and whatever list names it, no task of the workspace gets it.
    /// Where it was the last one on, the capability goes off instead, and
    /// this connection is the one that comes back with it.
    static func turnOffConnection(
        _ id: UUID, of package: PluginPackage, in workspace: Workspace, modelContext: ModelContext,
        rewriteMirror: ((Workspace) -> Bool)? = nil,
        persist: @MainActor (Workspace, ModelContext) throws -> Void = persistAndExport
    ) throws {
        guard !modelContext.hasChanges else { throw OperationError.pendingEdits }
        try PluginActivationAdmission.requireCurrent(in: workspace, modelContext: modelContext)
        let account = try account(id, in: modelContext)
        let binding = WorkspaceCapabilityActivation.activations(of: workspace)
            .filter { ConnectionSwitch.boundAccountIDs(on: $0).contains(id) }
        let isListed = WorkspaceCapabilityActivation.state(of: workspace).globalConnectorIDs.contains(id.uuidString)
        let off = ConnectionSwitch.offAccountIDs(in: workspace)
        guard isListed || (!binding.isEmpty && !off.contains(id)) else { return }
        let snapshot = WorkspaceCapabilityActivation.snapshot(workspace)
        let own = binding.first { $0.pluginID == package.id }
        let isLast = own.map { $0.isEnabled && ConnectionSwitch.boundAccountIDs(on: $0).subtracting(off).subtracting([id]).isEmpty } ?? false
        ConnectionSwitch.setOff(true, accountID: id, in: workspace)
        // With its capability off, or going off, it is the one that comes
        // back; unless it was off already before the others were.
        if let own, !own.isEnabled || isLast, !off.contains(id) {
            ConnectionSwitch.setOff(true, accountID: id, on: own, asLast: true)
        }
        WorkspaceCapabilityActivation.mutate(workspace) { state in
            state.globalConnectorIDs.removeAll { $0 == id.uuidString }
            if isLast { state.capabilityIDs.removeAll { $0 == package.id } }
        }
        workspace.updatedAt = Date()
        try saveConnections(workspace, restoring: snapshot, accounts: [account], package: package, modelContext: modelContext,
            rewriteMirror: rewriteMirror, persist: persist)
    }

    /// The plugins that would be on with no connection on once `account` is
    /// deleted, in each workspace: the last one going turns them off.
    static func emptiedActivations(byRemoving account: Connector, from workspaces: [Workspace]) -> [(Workspace, String)] {
        workspaces.flatMap { workspace -> [(Workspace, String)] in
            let off = ConnectionSwitch.offAccountIDs(in: workspace)
            return WorkspaceCapabilityActivation.activations(of: workspace)
                .filter { $0.isEnabled && ConnectionSwitch.boundAccountIDs(on: $0).subtracting(off) == [account.id] }
                .map { (workspace, $0.pluginID) }
        }
    }

    // MARK: - What a workspace keeps for a connection

    static func setProjects(
        _ projects: String, of id: UUID, package: PluginPackage, in workspace: Workspace, modelContext: ModelContext,
        persist: @MainActor (Workspace, ModelContext) throws -> Void = persistAndExport
    ) throws {
        guard !modelContext.hasChanges else { throw OperationError.pendingEdits }
        try PluginActivationAdmission.requireCurrent(in: workspace, modelContext: modelContext)
        let account = try account(id, in: modelContext)
        guard let key = ConnectionSwitch.projectsKey(forService: account.serviceType), account.configKeys.contains(key),
              let activation = WorkspaceCapabilityActivation.activation(for: package.id, in: workspace),
              ConnectionSwitch.boundAccountIDs(on: activation).contains(id) else { throw CapabilityConnectionError.notOfThisCapability }
        let snapshot = WorkspaceCapabilityActivation.snapshot(workspace)
        ConnectionSwitch.setProjects(projects, of: id, on: activation)
        guard WorkspaceCapabilityActivation.snapshot(workspace) != snapshot else { return }
        workspace.updatedAt = Date()
        try saveConnections(workspace, restoring: snapshot, accounts: [], package: package, modelContext: modelContext,
            rewriteMirror: nil, persist: persist)
    }

    // MARK: - A connection's own fields

    /// The changes of a connection's name, address and plain settings. They
    /// reach every workspace that uses it, so all their mirrors are rewritten.
    ///
    /// `movesKeys`: an account from before accounts had a private slot may
    /// keep its keys under a name made of its address. They move to a slot of
    /// its own in the same save, or a new address would lose them.
    static func edit(
        _ account: Connector, modelContext: ModelContext, movesKeys: Bool = false, restoring: () -> Void = {},
        persist: (ModelContext) throws -> Void = { try $0.save() }, rewriteMirror: ((Workspace) -> Bool)? = nil,
        vault: SecretStore = KeychainSecretStore(), _ change: (Connector) throws -> Void
    ) throws {
        guard !modelContext.hasChanges else { throw OperationError.pendingEdits }
        let scope = try ConnectorCredentialEditor.workspaceScope(of: account, modelContext: modelContext)
        try ConnectorCredentialEditor.requireReady(scope, modelContext: modelContext)
        let saved = ConnectorCredentialEditor.Snapshot(account)
        let identity = (name: account.name, address: account.baseURL)
        var moved: ConnectorCredentialGenerationTransaction?
        do {
            if movesKeys, account.credentialNamespaceID == nil, !account.credentialKeys.isEmpty {
                let prepared = try ConnectorCredentialGenerationTransaction.prepare(
                    account: account, isNew: false,
                    keeping: ConnectorCredentialEditor.keepingKeys(of: account, settingResolver: ConnectorSettingStorageSeam.resolver),
                    replacing: [], modelContext: modelContext, legacyHandling: .preservePending, vault: vault)
                moved = prepared
                prepared.apply(to: account)
                ConnectorCredentialEditor.retainCredentialFields(on: account, prepared: prepared)
            }
            try change(account)
            guard modelContext.hasChanges else { return }
            account.updatedAt = Date()
            switch PluginStateCommit.save(workspaceIDs: Array(scope), pluginIDs: [], kind: .configure,
                modelContext: modelContext, persist: persist, export: rewriteMirror) {
            case .completed: moved?.completed()
            case .pendingRecovery(let id): throw PluginOperationProblem.savedRecoveryPending(id)
            case .indeterminate(let id, _): throw PluginOperationProblem.commitUncertain(id)
            case .notCommitted: throw OperationError.saveFailed
            }
        } catch {
            guard !PluginOperationProblem.preventsRollback(error) else { throw error }
            modelContext.rollback()
            restoring()
            saved.restore(account)
            account.name = identity.name
            account.baseURL = identity.address
            PluginSavedStateRollback.finish(in: modelContext)
            moved?.discard()
            throw error
        }
    }

    /// One name in every workspace. A workspace that knew it by another one,
    /// because the name was taken there, learns the new one too.
    static func rename(
        _ account: Connector, to rawName: String, modelContext: ModelContext,
        persist: (ModelContext) throws -> Void = { try $0.save() }, rewriteMirror: ((Workspace) -> Bool)? = nil
    ) throws {
        guard let name = AccountDisplayName.sanitized(rawName) else { throw CapabilityConnectionError.emptyName }
        let workspaces = try workspacesUsing(account) { try modelContext.fetch(FetchDescriptor<Workspace>()) }
        if let taken = workspaces.first(where: {
            WorkspaceCapabilityActivation.uniqueAlias(name, serviceType: account.serviceType, in: $0, excluding: account.id) != name
        }) { throw CapabilityConnectionError.nameTaken(workspace: taken.name) }
        let aliased = workspaces.filter { WorkspaceCapabilityActivation.alias(of: account, in: $0) != account.name }
        guard name != account.name || !aliased.isEmpty else { return }
        for workspace in aliased { try PluginActivationAdmission.requireCurrent(in: workspace, modelContext: modelContext) }
        let snapshots = aliased.map { ($0, WorkspaceCapabilityActivation.snapshot($0)) }
        try edit(account, modelContext: modelContext,
            restoring: { snapshots.forEach { WorkspaceCapabilityActivation.restore($1, to: $0) } },
            persist: persist, rewriteMirror: rewriteMirror) { account in
            // A binding is given its name when it is made, so these are made
            // again, with their age and place as default. The off marks and
            // the projects are kept by the account's ID and stay.
            let bindings = aliased.flatMap(WorkspaceCapabilityActivation.activations(of:)).flatMap { activation in
                activation.bindings.filter { !$0.isDeleted && $0.account?.id == account.id }
                    .map { (activation: activation, componentID: $0.componentID, isDefault: $0.isDefault, createdAt: $0.createdAt) }
            }
            for activation in aliased.flatMap(WorkspaceCapabilityActivation.activations(of:)) {
                WorkspaceCapabilityActivation.unbind(account, from: activation)
            }
            account.name = name
            for binding in bindings {
                WorkspaceCapabilityActivation.bind(account, toComponent: binding.componentID, of: binding.activation,
                    isDefault: binding.isDefault, createdAt: binding.createdAt)
            }
        }
    }

    // MARK: - Private

    /// What a turn-on changed outside the workspace it was for.
    @MainActor
    private final class ConnectionUndo {
        var restore: () -> Void = {}
    }

    /// Gives the workspace the account and switches it on there. Returns
    /// what puts the account's owner back when the save fails.
    static func join(
        _ account: Connector, componentID: String, activation: PluginActivation, in workspace: Workspace, modelContext: ModelContext
    ) throws -> () -> Void {
        let restore = try shareIfOwnedElsewhere(account, than: workspace, modelContext: modelContext)
        if !ConnectionSwitch.boundAccountIDs(on: activation).contains(account.id) {
            WorkspaceCapabilityActivation.bind(account, toComponent: componentID, of: activation)
        }
        ConnectionSwitch.setOff(false, accountID: account.id, in: workspace)
        // The binding says it is on. A place on the workspace's own list
        // would keep it on after its capability is off.
        let id = account.id.uuidString
        if WorkspaceCapabilityActivation.state(of: workspace).globalConnectorIDs.contains(id) {
            WorkspaceCapabilityActivation.mutate(workspace) { $0.globalConnectorIDs.removeAll { $0 == id } }
        }
        return restore
    }

    /// An account one workspace owns goes away with it. Used in a second
    /// one it is shared first, so deleting the first deletes only its use.
    private static func shareIfOwnedElsewhere(
        _ account: Connector, than workspace: Workspace, modelContext: ModelContext
    ) throws -> () -> Void {
        guard !account.isGlobal else { return {} }
        let owner = try modelContext.fetch(FetchDescriptor<Workspace>()).first { $0.connectors.contains { $0 === account } }
        guard owner !== workspace else { return {} }
        if let owner { try PluginActivationAdmission.requireCurrent(in: owner, modelContext: modelContext) }
        let before = (namespace: account.credentialNamespaceID, updatedAt: account.updatedAt, owner: owner?.updatedAt)
        // Its owner keeps it by its binding. Not `promoteToShared`: that also
        // lists one nothing binds, and would turn it on there.
        ConnectionSwitch.share(account)
        account.updatedAt = Date()
        owner?.updatedAt = Date()
        return {
            if account.isGlobal { account.isGlobal = false }
            if let owner {
                if !owner.connectors.contains(where: { $0 === account }) { account.workspace = owner }
                if let updatedAt = before.owner, owner.updatedAt != updatedAt { owner.updatedAt = updatedAt }
            }
            if account.credentialNamespaceID != before.namespace { account.credentialNamespaceID = before.namespace }
            if account.updatedAt != before.updatedAt { account.updatedAt = before.updatedAt }
        }
    }

    /// The accounts tasks of `workspace` get by another way than
    /// `activation`: turning this capability on must not take those away.
    static func onWithout(_ activation: PluginActivation, in workspace: Workspace) -> Set<UUID> {
        let bound = WorkspaceCapabilityActivation.activations(of: workspace)
            .filter { $0 !== activation && $0.isEnabled }.flatMap(ConnectionSwitch.boundAccountIDs(on:))
        let listed = WorkspaceCapabilityActivation.state(of: workspace).globalConnectorIDs.compactMap(UUID.init(uuidString:))
        return Set(bound).union(listed).subtracting(ConnectionSwitch.offAccountIDs(in: workspace))
    }

    static func switchOffOthers(than id: UUID, on activation: PluginActivation, onAlready: Set<UUID>) {
        for other in ConnectionSwitch.boundAccountIDs(on: activation) where other != id && !onAlready.contains(other) {
            ConnectionSwitch.setOff(true, accountID: other, on: activation)
        }
    }

    static func saveConnections(
        _ workspace: Workspace, restoring snapshot: WorkspaceCapabilityActivation.Snapshot, accounts: [Connector],
        package: PluginPackage, modelContext: ModelContext, rewriteMirror: ((Workspace) -> Bool)?,
        persist: @MainActor (Workspace, ModelContext) throws -> Void, restore: () -> Void = {}
    ) throws {
        do {
            try save(workspace, modelContext: modelContext, restoring: snapshot, accounts: accounts, pluginIDs: [package.id],
                kind: .accountChange, rewriteMirror: rewriteMirror, persist: { try persist($0, $1) })
        } catch {
            guard !PluginOperationProblem.preventsRollback(error) else { throw error }
            restore()
            PluginSavedStateRollback.finish(in: modelContext)
            throw error
        }
    }
}
