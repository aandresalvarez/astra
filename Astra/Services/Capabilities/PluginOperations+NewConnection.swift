import Foundation
import SwiftData
import ASTRACore
import ASTRAModels
import ASTRAPersistence

/// A new connection as a page's form filled it in.
struct CapabilityConnectionDraft {
    var name: String
    var address: String
    /// By `CapabilityConnectionField.key`; the address is not one of them.
    var values: [String: String]
}

extension PluginOperations {
    /// A draft checked against the definition, before anything is written.
    @MainActor
    struct NewConnection {
        let id: UUID
        let name: String
        let address: String
        let credentials: [String: String]
        let settings: [String: String]
        let componentID: String
        let connector: PluginConnector
        let package: PluginPackage

        init(_ draft: CapabilityConnectionDraft, package: PluginPackage, componentID: String, id: UUID = UUID()) throws {
            guard let connector = CapabilityConnectionFields.connector(for: componentID, in: package) else {
                throw CapabilityConnectionError.notOfThisCapability
            }
            guard let name = AccountDisplayName.sanitized(draft.name) else { throw CapabilityConnectionError.emptyName }
            let kind = CapabilityConnectionFields.kind(of: connector, in: package)
            func value(_ key: String) -> String { (draft.values[key] ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }
            let address = draft.address.trimmingCharacters(in: .whitespacesAndNewlines)
            for field in kind.fields where field.isRequired {
                let filled = field.kind == .address ? address : value(field.key)
                guard !filled.isEmpty else { throw CapabilityConnectionError.missingField(label: field.label) }
            }
            if kind.fields.contains(where: { $0.kind == .address }) {
                self.address = try checkedAddress(address, of: connector, in: package)
            } else {
                self.address = connector.baseURL
            }
            var credentials: [String: String] = [:], settings: [String: String] = [:]
            for field in kind.fields where !value(field.key).isEmpty {
                switch field.kind {
                case .address: break
                case .identifier, .secret: credentials[field.key] = value(field.key)
                case .setting: settings[field.key] = value(field.key)
                }
            }
            self.id = id
            self.name = name
            self.credentials = credentials
            self.settings = settings
            self.componentID = componentID
            self.connector = connector
            self.package = package
        }
    }

    /// The address, once it is one a key may be sent to.
    static func checkedAddress(_ address: String, of connector: PluginConnector, in package: PluginPackage) throws -> String {
        let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed == connector.baseURL, ConnectorPreflightService.isPlaceholderBaseURL(trimmed) {
            throw CapabilityConnectionError.badAddress("This is only an example. Enter the address of your own site.")
        }
        if let problem = PluginConnectorFieldTrust.endpointProblem(trimmed)
            ?? PluginConnectorFieldTrust.credentialTransportViolation(of: connector, in: package, baseURL: trimmed) {
            throw CapabilityConnectionError.badAddress(problem)
        }
        return trimmed
    }

    /// Adds the connection to a workspace that has the capability on: the
    /// row, its keys and its switch in one save.
    static func addConnection(
        _ new: NewConnection, in workspace: Workspace, modelContext: ModelContext,
        rewriteMirror: ((Workspace) -> Bool)? = nil, persist: @MainActor (Workspace, ModelContext) throws -> Void = persistAndExport
    ) throws {
        guard !modelContext.hasChanges else { throw OperationError.pendingEdits }
        try PluginActivationAdmission.requireCurrent(in: workspace, modelContext: modelContext)
        guard let activation = WorkspaceCapabilityActivation.activation(for: new.package.id, in: workspace), activation.isEnabled else {
            throw OperationError.notAdded(pluginID: new.package.id)
        }
        guard !PluginRuntimeProjection.awaitsUpdate(activation, to: new.package) else { throw CapabilityConnectionError.updateFirst }
        // Read before the change, or the first read of a list after a rollback
        // ends ASTRA on macOS 27.
        SwiftDataPluginRelationshipPreparation.prepare(workspace)
        let snapshot = WorkspaceCapabilityActivation.snapshot(workspace)
        let staged = StagedKeys()
        do {
            let account = try insert(new, into: activation, of: workspace, modelContext: modelContext, staged: staged)
            workspace.updatedAt = Date()
            try save(workspace, modelContext: modelContext, restoring: snapshot, accounts: [account], pluginIDs: [new.package.id],
                kind: .add, rewriteMirror: rewriteMirror, persist: { try persist($0, $1) })
            staged.prepared?.completed()
        } catch {
            guard !PluginOperationProblem.preventsRollback(error) else { throw error }
            // Also for a refused key, which stops this before any save.
            staged.takeAccountBack()
            modelContext.rollback()
            WorkspaceCapabilityActivation.restore(snapshot, to: workspace)
            PluginSavedStateRollback.finish(in: modelContext)
            staged.prepared?.discard()
            throw error
        }
    }

    /// The same as part of the Add that turns the capability on with it.
    static func adding(_ new: NewConnection) -> CapabilityInstaller.ConnectionChoice {
        let staged = StagedKeys()
        return .init(apply: { activation, workspace, modelContext in
            let onAlready = onWithout(activation, in: workspace)
            let account = try insert(new, into: activation, of: workspace, modelContext: modelContext, staged: staged)
            switchOffOthers(than: account.id, on: activation, onAlready: onAlready)
            return [account]
        }, completed: { staged.prepared?.completed() }, undo: { staged.takeAccountBack() }, discard: { staged.prepared?.discard() })
    }

    @MainActor
    private final class StagedKeys {
        var prepared: ConnectorCredentialGenerationTransaction?
        var account: Connector?

        /// Before the rollback: that one forgets the new row, but on macOS 26
        /// the workspace still lists it, and pages and tasks read that list.
        func takeAccountBack() {
            guard let account else { return }
            account.workspace?.connectors.removeAll { $0 === account }
            self.account = nil
        }
    }

    private static func insert(
        _ new: NewConnection, into activation: PluginActivation, of workspace: Workspace, modelContext: ModelContext, staged: StagedKeys
    ) throws -> Connector {
        guard WorkspaceCapabilityActivation.uniqueAlias(new.name, serviceType: new.connector.serviceType, in: workspace) == new.name else {
            throw CapabilityConnectionError.nameTaken(workspace: workspace.name)
        }
        let stored = PluginConnectorFieldTrust.asStored(new.connector, in: new.package)
        let account = Connector(
            name: new.name, serviceType: new.connector.serviceType, icon: new.connector.icon,
            connectorDescription: new.connector.description, baseURL: new.address, authMethod: new.connector.authMethod
        )
        account.id = new.id
        account.notes = new.connector.notes
        account.credentialKeys = stored.credentialHints.map { ConnectorCredentialKey.canonical($0.key) }
        account.credentialValues = Array(repeating: "", count: account.credentialKeys.count)
        account.configKeys = PluginAccountFieldLayout.configurationKeys(hints: stored.configHints)
        let defaults = PluginAccountFieldLayout.defaults(in: new.package)
        account.configValues = account.configKeys.map { new.settings[$0] ?? defaults[$0] ?? "" }
        CapabilityResourceOrigin.stamp(account, package: new.package, componentID: new.componentID)
        modelContext.insert(account)
        account.workspace = workspace
        staged.account = account
        let prepared = try ConnectorCredentialGenerationTransaction.prepare(
            account: account, isNew: true, keeping: Set(account.credentialKeys),
            replacing: Set(new.credentials.keys.map(ConnectorCredentialKey.canonical)), modelContext: modelContext,
            declaredFormats: PluginAccountCredentialCutoverPlan.formats(of: stored)
        )
        staged.prepared = prepared
        prepared.apply(to: account)
        for hint in stored.credentialHints {
            guard let value = new.credentials[hint.key] else { continue }
            prepared.noteWriteAttempt()
            let outcome = account.saveCredentialChecked(key: hint.key, value: value, allowUserInteraction: true, declaredFormat: hint.format)
            guard outcome.isSaved else {
                throw refusal(of: outcome, label: CapabilityConnectionFields.label(for: hint.key, serviceType: new.connector.serviceType), key: hint.key)
            }
        }
        WorkspaceCapabilityActivation.bind(account, toComponent: new.componentID, of: activation)
        return account
    }

    /// Why a key was not saved, in the words of the rule that refused it.
    static func refusal(of outcome: ConnectorCredentialSaveOutcome, label: String, key: String) -> Error {
        guard let verdict = outcome.rejection else { return OperationError.secretSaveFailed(key: label) }
        return CapabilityConnectionError.valueRefused(verdict.message(forKey: key) ?? "\(label) is not in the form this service uses.")
    }
}
