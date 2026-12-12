import Foundation
import SwiftData
import ASTRAModels

/// The caller's cached graph is not deletion authority. Validate the saved
/// account, bindings and mirror owners before deriving cleanup from that graph.
///
/// The saved state is read in two temporary contexts, and neither faults
/// both directions of one relationship pair: a context that does is retained,
/// with its container and every row it read, for the rest of the process.
/// The account and its bindings are read one way (to-one links, and each
/// activation's `bindings`); the workspaces that use it the other (their
/// `connectors`, activations and attachments).
@MainActor
enum PluginAccountDeletionAdmission {
    static func currentWorkspaces(
        for account: Connector, modelContext: ModelContext, confirmedScope: PluginAccountDeletionScope? = nil
    ) throws -> [Workspace] {
        let saved = ModelContext(modelContext.container)
        saved.autosaveEnabled = false
        let id = account.id
        var query = FetchDescriptor<Connector>(predicate: #Predicate { $0.id == id })
        query.fetchLimit = 2
        let rows = try saved.fetch(query)
        guard rows.count == 1, let stored = rows.first,
              ConnectorSavedAccountState.matches(stored, account),
              stored.configKeys == account.configKeys, stored.configValues == account.configValues,
              try savedBindings(of: id, in: saved) == bindings(of: account)
        else { throw PluginOperations.OperationError.workspaceChanged }
        let current = try modelContext.fetch(FetchDescriptor<Workspace>())
        let scope = ModelContext(modelContext.container)
        scope.autosaveEnabled = false
        let persisted = try scope.fetch(FetchDescriptor<Workspace>())
        let expectedScope = try PluginOperations.workspacesUsing(account) { current }
        let actualScope = try PluginOperations.workspacesUsing(savedAccountID: id, among: persisted, modelContext: scope)
        guard Set(expectedScope.map(\.id)) == Set(actualScope.map(\.id)) else {
            throw PluginOperations.OperationError.workspaceChanged
        }
        if let confirmedScope {
            guard confirmedScope.accountID == account.id,
                  Set(confirmedScope.workspaces.map(\.id)) == Set(actualScope.map(\.id))
            else { throw PluginOperations.OperationError.workspaceChanged }
        }
        for workspace in expectedScope {
            try PluginActivationAdmission.requireCurrent(in: workspace, modelContext: modelContext)
        }
        return current
    }

    private struct Binding: Equatable {
        let id: UUID
        let componentID: String
        let isDefault: Bool
        let createdAt: Date
        let alias: String
        let accountID: UUID?
        let activation: PluginActivationRecord?
    }

    /// `bindings(of:)` of the saved account `id`, without its
    /// `accountBindings` or a binding's `activation`: the bindings are the
    /// saved ones whose `account` it is, and each one's activation is the
    /// saved activation whose `bindings` hold it. One no activation holds,
    /// an orphan, has none, as its own `activation` would be nil.
    private static func savedBindings(of id: UUID, in context: ModelContext) throws -> [Binding] {
        var activations: [ObjectIdentifier: PluginActivation] = [:]
        for activation in try context.fetch(FetchDescriptor<PluginActivation>()) {
            for binding in activation.bindings { activations[ObjectIdentifier(binding)] = activation }
        }
        return try context.fetch(FetchDescriptor<AccountBinding>())
            .filter { !$0.isDeleted && $0.account?.id == id }
            .sorted { $0.id.uuidString < $1.id.uuidString }
            .map {
                Binding(id: $0.id, componentID: $0.componentID, isDefault: $0.isDefault,
                    createdAt: $0.createdAt, alias: $0.alias, accountID: $0.account?.id,
                    activation: activations[ObjectIdentifier($0)].map { PluginActivationRecord($0) })
            }
    }

    private static func bindings(of account: Connector) -> [Binding] {
        account.accountBindings.filter { !$0.isDeleted }.sorted { $0.id.uuidString < $1.id.uuidString }.map {
            Binding(id: $0.id, componentID: $0.componentID, isDefault: $0.isDefault,
                createdAt: $0.createdAt, alias: $0.alias, accountID: $0.account?.id,
                activation: $0.activation.map { PluginActivationRecord($0) })
        }
    }
}
