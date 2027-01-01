import Foundation
import SwiftData
import ASTRACore
import ASTRAModels
import ASTRAPersistence

/// A connection as one workspace knows it, read from the live model.
struct CapabilityConnectionHere: Identifiable, Equatable, Sendable {
    let id: UUID
    let componentID: String
    /// The name this workspace uses for it.
    let name: String
    let address: String
    let isOn: Bool
    let isDefault: Bool
    let takesProjects: Bool
    let ownProjects: String
    /// The projects of this workspace; empty when it uses the connection's own.
    let projects: String
}

/// What one workspace says about a connection it uses.
struct CapabilityWorkspaceSettings: Equatable, Sendable {
    var projects: String
}

/// Things a person made, which no capability owns.
enum CapabilityOwnKind: Sendable {
    case skill, connector, tool
}

/// Everything the capability pages do. Each change is one save: when it
/// throws, nothing was changed, unless `mayBeSaved` says otherwise.
///
/// None of them saves or drops a person's other unsaved edits: with some in
/// the window's context, a change runs in its own (`PluginAddContext`).
extension CapabilityCatalogActionService {
    // MARK: - Switches

    func setConnection(_ connection: UUID, on: Bool, of package: PluginPackage, in workspace: Workspace, modelContext: ModelContext) throws {
        try setConnection(connection, on: on, of: package, in: workspace, modelContext: modelContext, approvalStore: CapabilityApprovalStore())
    }

    func setConnection(
        _ connection: UUID, on: Bool, of package: PluginPackage, in workspace: Workspace, modelContext: ModelContext,
        approvalStore: CapabilityApprovalStore
    ) throws {
        let traceID = AuditTrace.make("connection-switch")
        try change(workspace, modelContext: modelContext, operation: on ? "connection_on" : "connection_off", connection: connection, traceID: traceID) { target, context in
            if !on {
                try sourceStore.exclusively(pluginID: package.id) {
                    try PluginOperations.turnOffConnection(connection, of: package, in: target, modelContext: context)
                }
            } else if WorkspaceCapabilityActivation.activation(for: package.id, in: target)?.isEnabled == true {
                try sourceStore.exclusively(pluginID: package.id) {
                    try PluginOperations.turnOnConnection(connection, of: package, in: target, modelContext: context)
                }
            } else {
                let definition = installed(package)
                try addHere(definition, target, context, approvalStore, traceID, .turningOn(connection, of: definition))
            }
        }
    }

    /// "Turn on in…", for one workspace.
    func turnOnConnection(_ connection: UUID, of package: PluginPackage, in workspace: Workspace, modelContext: ModelContext) throws {
        try setConnection(connection, on: true, of: package, in: workspace, modelContext: modelContext)
    }

    /// The whole capability: one without connections, or all of them at once.
    /// Turned on again, the connections that were on come back.
    func setCapability(_ package: PluginPackage, on: Bool, in workspace: Workspace, modelContext: ModelContext) throws {
        let traceID = AuditTrace.make("capability-switch")
        guard on else {
            try change(workspace, modelContext: modelContext, operation: "capability_off", traceID: traceID) { target, context in
                let result = disable(package, workspace: target, modelContext: context, traceID: traceID)
                if let problem = result.problem { throw problem }
            }
            return
        }
        try change(workspace, modelContext: modelContext, operation: "capability_on", traceID: traceID) { target, context in
            try addHere(installed(package), target, context, CapabilityApprovalStore(), traceID, nil)
        }
    }

    func makeDefaultConnection(_ connection: UUID, of package: PluginPackage, in workspace: Workspace, modelContext: ModelContext) throws {
        try change(workspace, modelContext: modelContext, operation: "connection_default", connection: connection) { target, context in
            let account = try PluginOperations.account(connection, in: context)
            let binding = WorkspaceCapabilityActivation.activation(for: package.id, in: target)?.bindings
                .first { !$0.isDeleted && $0.account?.id == connection }
            guard let binding else { throw CapabilityConnectionError.notOfThisCapability }
            try PluginOperations.makeDefault(account, componentID: binding.componentID, package: package, in: target, modelContext: context)
        }
    }

    /// The switch of a shared thing a person made. What belongs to the
    /// workspace itself is on while it exists.
    func setOwn(_ kind: CapabilityOwnKind, id: UUID, on: Bool, in workspace: Workspace, modelContext: ModelContext) throws {
        try change(workspace, modelContext: modelContext, operation: on ? "own_on" : "own_off") { target, context in
            guard !context.hasChanges else { throw PluginOperations.OperationError.pendingEdits }
            try PluginActivationAdmission.requireCurrent(in: target, modelContext: context)
            let snapshot = WorkspaceCapabilityActivation.snapshot(target)
            var accounts: [Connector] = []
            switch kind {
            case .connector:
                let account = try PluginOperations.account(id, in: context)
                guard account.isGlobal else { throw CapabilityConnectionError.cannotTurnOff }
                if on {
                    CapabilitySharing.enableShared(account, in: target)
                } else {
                    CapabilitySharing.disableShared(account, in: target)
                    ConnectionSwitch.setOff(true, accountID: id, in: target)
                }
                accounts = [account]
            case .skill:
                guard let skill = try context.fetch(FetchDescriptor<Skill>(predicate: #Predicate { $0.id == id })).first else {
                    throw CapabilityConnectionError.gone
                }
                guard skill.isGlobal else { throw CapabilityConnectionError.cannotTurnOff }
                WorkspaceCapabilityActivation.mutate(target) { state in
                    guard on else { state.globalSkillIDs.removeAll { $0 == id.uuidString }; return }
                    // Its shared tools and connectors come with it, as when
                    // it is added from the list of capabilities.
                    state.enableGlobalSkill(id.uuidString)
                    for connector in skill.connectors where connector.isGlobal { state.enableGlobalConnector(connector.id.uuidString) }
                    for tool in skill.localTools where tool.isGlobal { state.enableGlobalTool(tool.id.uuidString) }
                }
            case .tool:
                guard let tool = try context.fetch(FetchDescriptor<LocalTool>(predicate: #Predicate { $0.id == id })).first else {
                    throw CapabilityConnectionError.gone
                }
                guard tool.isGlobal else { throw CapabilityConnectionError.cannotTurnOff }
                if on { CapabilitySharing.enableShared(tool, in: target) } else { CapabilitySharing.disableShared(tool, in: target) }
            }
            target.updatedAt = Date()
            try PluginOperations.save(target, modelContext: context, restoring: snapshot, accounts: accounts, kind: .configure)
        }
    }

    // MARK: - A connection

    /// A new connection, on in `workspace` only.
    func addConnection(
        _ draft: CapabilityConnectionDraft, of package: PluginPackage, component: String, in workspace: Workspace, modelContext: ModelContext
    ) throws -> UUID {
        try addConnection(draft, of: package, component: component, in: workspace, modelContext: modelContext, approvalStore: CapabilityApprovalStore())
    }

    func addConnection(
        _ draft: CapabilityConnectionDraft, of package: PluginPackage, component: String, in workspace: Workspace, modelContext: ModelContext,
        approvalStore: CapabilityApprovalStore
    ) throws -> UUID {
        let definition = installed(package)
        let new = try PluginOperations.NewConnection(draft, package: definition, componentID: component)
        let traceID = AuditTrace.make("connection-add")
        try change(workspace, modelContext: modelContext, operation: "connection_add", connection: new.id, traceID: traceID) { target, context in
            if WorkspaceCapabilityActivation.activation(for: package.id, in: target)?.isEnabled == true {
                try sourceStore.exclusively(pluginID: package.id) {
                    try PluginOperations.addConnection(new, in: target, modelContext: context)
                }
            } else {
                try addHere(definition, target, context, approvalStore, traceID, .adding(new))
            }
        }
        return new.id
    }

    func rename(_ connection: UUID, to name: String, modelContext: ModelContext) throws {
        try change(connection, modelContext: modelContext, operation: "connection_rename") { account, context in
            try PluginOperations.rename(account, to: name, modelContext: context)
        }
    }

    func setAddress(_ address: String, of connection: UUID, modelContext: ModelContext) throws {
        try change(connection, modelContext: modelContext, operation: "connection_address") { account, context in
            let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed != account.baseURL else { return }
            if let problem = PluginConnectorFieldTrust.endpointProblem(trimmed) ?? ConnectorSecurityPolicy.credentialTransportViolation(
                baseURL: trimmed, authMethod: account.authMethod, credentialKeys: account.credentialKeys) {
                throw CapabilityConnectionError.badAddress(problem)
            }
            try forgettingCheck(of: connection) {
                try PluginOperations.edit(account, modelContext: context, movesKeys: true) { $0.baseURL = trimmed }
            }
        }
    }

    /// Replaces keys, all of them or none. A single one that the definition
    /// does not require can also be emptied.
    func saveKeys(_ values: [String: String], of connection: UUID, modelContext: ModelContext) throws {
        try change(connection, modelContext: modelContext, operation: "connection_keys") { account, context in
            let known = Set(account.credentialKeys.map(ConnectorCredentialKey.canonical))
            func isKnown(_ key: String) -> Bool { known.contains(ConnectorCredentialKey.canonical(key)) }
            let empty = values.first { $0.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }?.key
            // The definition is read only when the account cannot say it alone.
            let optional = empty == nil && values.keys.allSatisfy(isKnown) ? [] : Set(Self.optionalKeys(
                of: PluginAccountRecord(account), definitions: CapabilityRuntimeResourceMatcher.packageDefinitions(library: library)
            ).map(ConnectorCredentialKey.canonical))
            guard !values.isEmpty, values.keys.allSatisfy({ isKnown($0) || optional.contains(ConnectorCredentialKey.canonical($0)) }) else {
                throw CapabilityConnectionError.notOfThisCapability
            }
            if let empty {
                // Emptied on purpose. With others it could not be one save.
                guard values.count == 1, optional.contains(ConnectorCredentialKey.canonical(empty)) else {
                    throw CapabilityConnectionError.missingField(label: CapabilityConnectionFields.label(for: empty, serviceType: account.serviceType))
                }
                guard isKnown(empty) else { return }
                return try forgettingCheck(of: connection) {
                    try ConnectorCredentialEditor.remove(empty, from: account, modelContext: context)
                }
            }
            try forgettingCheck(of: connection) {
                guard let refused = try ConnectorCredentialEditor.save(values, on: account, modelContext: context) else { return }
                throw PluginOperations.refusal(of: refused.outcome,
                    label: CapabilityConnectionFields.label(for: refused.key, serviceType: account.serviceType), key: refused.key)
            }
        }
    }

    /// A plain field of the connection itself, such as its own projects.
    func setConnectionSetting(_ value: String, forKey key: String, of connection: UUID, modelContext: ModelContext) throws {
        try change(connection, modelContext: modelContext, operation: "connection_setting") { account, context in
            let definitions = CapabilityRuntimeResourceMatcher.packageDefinitions(library: library)
            guard CapabilityConnectionFields.plainSettingKeys(of: account, definitions: definitions).contains(key) else {
                throw CapabilityConnectionError.notOfThisCapability
            }
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard account.configValue(key) != trimmed else { return }
            try PluginOperations.edit(account, modelContext: context) { $0.setConfigValue(key, value: trimmed) }
        }
    }

    /// An e-mail or a login name that is kept with the keys and may be shown.
    func identifiers(of connection: UUID, modelContext: ModelContext) async -> CapabilityConnectionIdentifiers {
        guard let account = try? PluginOperations.account(connection, in: modelContext) else { return .init() }
        let facts = PluginCredentialReadiness.Account(account)
        return await Task.detached(priority: .userInitiated) { CapabilityConnectionIdentifiers.read(facts) }.value
    }

    /// Asks the service, and remembers the answer for the pages.
    func checkConnection(_ connection: UUID, modelContext: ModelContext) async -> CapabilityConnectionCheck {
        await askConnection(connection, modelContext: modelContext).check
    }

    /// The same, and says whether the answer still counts.
    func askConnection(_ connection: UUID, modelContext: ModelContext) async -> CapabilityConnectionAnswer {
        await askConnection(connection, modelContext: modelContext, checks: .shared) { record, optionalKeys in
            await CapabilityConnectionChecker.check(record, optionalKeys: optionalKeys)
        }
    }

    func askConnection(
        _ connection: UUID, modelContext: ModelContext, checks: CapabilityConnectionCheckStore,
        with check: @escaping @Sendable (PluginAccountRecord, Set<String>) async -> CapabilityConnectionCheck
    ) async -> CapabilityConnectionAnswer {
        guard let account = try? PluginOperations.account(connection, in: modelContext) else {
            return CapabilityConnectionAnswer(check: CapabilityConnectionCheck(result: .notCheckable, date: Date()), isCurrent: false)
        }
        let subject = CapabilityConnectionCheck.subject(of: account)
        let asked = PluginAccountRecord(account)
        let library = library
        var answer = await Task.detached(priority: .userInitiated) {
            await check(asked, Self.optionalKeys(of: asked, definitions: CapabilityRuntimeResourceMatcher.packageDefinitions(library: library)))
        }.value
        // An answer about an address or a key that was replaced meanwhile
        // says nothing about the connection as it is now.
        answer.subject = subject
        let now = try? PluginOperations.account(connection, in: modelContext)
        let isCurrent = now.map(CapabilityConnectionCheck.subject(of:)) == subject
        if isCurrent, answer.result != .notCheckable { checks.remember(answer, of: connection) }
        return CapabilityConnectionAnswer(check: answer, isCurrent: isCurrent)
    }

    /// Today's editors save without these pages: after one was open, a check of
    /// what it changed goes, and the pages read everything again.
    func editorClosed(modelContext: ModelContext, checks: CapabilityConnectionCheckStore? = nil) {
        if let accounts = try? modelContext.fetch(FetchDescriptor<Connector>()) {
            let subjects = accounts.filter { !$0.isDeleted }.map { ($0.id, CapabilityConnectionCheck.subject(of: $0)) }
            (checks ?? .shared).forgetOutdated(Dictionary(subjects, uniquingKeysWith: { first, _ in first }))
        }
        CapabilityCatalogPersistenceEvents.post(.global)
    }

    /// Settings that are kept as keys but need no value.
    nonisolated static func optionalKeys(of account: PluginAccountRecord, definitions: [PluginPackage]) -> Set<String> {
        guard let package = definitions.first(where: { $0.id == account.originPackageID }),
              let connector = account.originComponentID.flatMap({ CapabilityConnectionFields.connector(for: $0, in: package) }) else { return [] }
        return Set(CapabilityConnectionFields.kind(of: connector, in: package).fields
            .filter { !$0.isRequired && $0.kind != .setting }.map(\.key))
    }

    /// The workspaces a person must be told about before removing it.
    func removalScope(of connection: UUID, modelContext: ModelContext) throws -> PluginAccountDeletionScope {
        try PluginAccountDeletionScope.capture(PluginOperations.account(connection, in: modelContext))
    }

    /// What else a person must know: whether it has keys, and what goes off
    /// because this was its last connection there.
    func removalEffects(of connection: UUID, modelContext: ModelContext) throws -> CapabilityConnectionRemovalEffects {
        let account = try PluginOperations.account(connection, in: modelContext)
        let emptied = PluginOperations.emptiedActivations(byRemoving: account, from: try PluginOperations.workspacesUsing(account))
        return CapabilityConnectionRemovalEffects(
            hasKeys: account.isStanfordOutlookMail || !account.credentialKeys.isEmpty,
            turnsOff: Dictionary(grouping: emptied, by: \.1).mapValues { $0.map(\.0.nameInSentence) }
        )
    }

    /// Removes the connection and its keys everywhere. A capability it was
    /// the last connection of goes off in that workspace.
    func removeConnection(_ connection: UUID, confirmedScope: PluginAccountDeletionScope, modelContext: ModelContext) throws {
        try change(connection, modelContext: modelContext, operation: "connection_remove") { account, context in
            try forgettingCheck(of: connection) {
                try PluginOperations.deleteAccount(account, modelContext: context, confirmedScope: confirmedScope, turnsOffEmptied: true)
            }
        }
    }

    // MARK: - One workspace

    func workspaceSettings(of connection: UUID, package: PluginPackage, in workspace: Workspace) -> CapabilityWorkspaceSettings {
        let activation = WorkspaceCapabilityActivation.activation(for: package.id, in: workspace)
        return CapabilityWorkspaceSettings(projects: activation.map { ConnectionSwitch.projects(of: connection, on: $0) } ?? "")
    }

    func setWorkspaceSettings(
        _ settings: CapabilityWorkspaceSettings, of connection: UUID, package: PluginPackage, in workspace: Workspace, modelContext: ModelContext
    ) throws {
        try change(workspace, modelContext: modelContext, operation: "connection_projects", connection: connection) { target, context in
            try PluginOperations.setProjects(settings.projects, of: connection, package: package, in: target, modelContext: context)
        }
    }

    /// Every connection of `package` this workspace knows, on or off. Reads
    /// the live model only: call it when a page is built, not once per row.
    func connections(of package: PluginPackage, in workspace: Workspace) -> [CapabilityConnectionHere] {
        let activation = WorkspaceCapabilityActivation.activation(for: package.id, in: workspace)
        let bindings = (activation?.bindings ?? []).filter { !$0.isDeleted }
        var componentIDs: [UUID: String] = [:]
        var accounts: [Connector] = []
        for binding in bindings {
            guard let account = binding.account, !account.isDeleted, componentIDs[account.id] == nil else { continue }
            componentIDs[account.id] = binding.componentID
            accounts.append(account)
        }
        // One the plugin made here that nothing binds any more.
        for account in workspace.connectors where !account.isDeleted && account.originPackageID == package.id && componentIDs[account.id] == nil {
            componentIDs[account.id] = account.originComponentID ?? ""
            accounts.append(account)
        }
        // One that only the workspace's shared list names: tasks get it too.
        let listed = Set(WorkspaceCapabilityActivation.state(of: workspace).globalConnectorIDs.compactMap(UUID.init(uuidString:)))
            .subtracting(componentIDs.keys)
        if !listed.isEmpty, let modelContext = workspace.modelContext {
            let shared = (try? modelContext.fetch(FetchDescriptor<Connector>(predicate: #Predicate { listed.contains($0.id) }))) ?? []
            for account in shared where !account.isDeleted && account.originPackageID == package.id {
                componentIDs[account.id] = account.originComponentID ?? ""
                accounts.append(account)
            }
        }
        let on = ConnectionSwitch.onAccountIDs(in: workspace)
        let defaults = ConnectionSwitch.defaultAccountIDs(in: workspace)
        return accounts.map { account in
            let key = ConnectionSwitch.projectsKey(forService: account.serviceType)
            return CapabilityConnectionHere(
                id: account.id, componentID: componentIDs[account.id] ?? "",
                name: WorkspaceCapabilityActivation.alias(of: account, in: workspace), address: account.baseURL,
                isOn: on.contains(account.id), isDefault: defaults.contains(account.id),
                takesProjects: key.map(account.configKeys.contains) ?? false,
                ownProjects: key.map(account.configValue) ?? "",
                projects: activation.map { ConnectionSwitch.projects(of: account.id, on: $0) } ?? ""
            )
        }.sorted { ($0.name.lowercased(), $0.id.uuidString) < ($1.name.lowercased(), $1.id.uuidString) }
    }

    // MARK: - An earlier change that is not finished

    /// Whether a change to the files of a capability waits. It stops every
    /// change, in all workspaces, and `pendingStateRecoveries` leaves it out.
    func fileRecoveryIsPending(modelContext: ModelContext) async -> Bool {
        if (try? hasPendingFileReceipt(modelContext: modelContext)) != false { return true }
        let library = library
        return await Task.detached(priority: .userInitiated) {
            let journal = PluginFileOperationJournal(library: library, approvals: CapabilityApprovalStore())
            // Files that cannot be read stop a change as well.
            return (try? journal.pendingIDs().isEmpty) != true
        }.value
    }

    /// Finishes it, or takes it back, as each start of ASTRA does.
    func finishFileRecovery(modelContext: ModelContext) throws {
        let left = PluginSourceOperationRecovery(library: library, store: sourceStore).resumePending(modelContext: modelContext)
        defer { CapabilityCatalogPersistenceEvents.post(.global) }
        guard left == 0, try !hasPendingFileReceipt(modelContext: modelContext) else { throw PluginDefinitionChange.Failure.recoveryPending }
    }

    private func hasPendingFileReceipt(modelContext: ModelContext) throws -> Bool {
        try PluginPendingOperations.capture(modelContext: modelContext).contains { $0.snapshot.manifestDigest != nil }
    }

    /// Why an earlier change could not be finished now: the one with the ID
    /// `operation`, or without one the change to files. A folder that is not
    /// there is the usual reason, so it is looked for, only after a failure.
    func recoveryObstacle(after error: Error, operation: UUID? = nil, modelContext: ModelContext) -> String {
        switch error {
        case PluginSourceStoreError.libraryBusy, PluginSourceStoreError.pluginBusy: return Self.message(for: error)
        default: break
        }
        let changes = ((try? PluginPendingOperations.capture(modelContext: modelContext)) ?? []).map(\.snapshot)
            .filter { operation == nil ? $0.manifestDigest != nil : $0.id == operation }
        let waiting = Set(changes.flatMap(\.workspaceIDs))
        let names = ((try? modelContext.fetch(FetchDescriptor<Workspace>(sortBy: [SortDescriptor(\.name)]))) ?? []).filter { workspace in
            guard waiting.contains(workspace.id) else { return false }
            let target = WorkspaceConfigManager.autoExportTarget(for: workspace.primaryPath)
            return target.url == nil && target.reason != "primary_path_empty"
        }.map(\.name)
        guard !names.isEmpty else {
            return "ASTRA could not finish it. Check that it can write to the folders of your workspaces, then try again."
        }
        let places = names.formatted(.list(type: .and).locale(Locale(identifier: "en_US")))
        return names.count == 1
            ? "ASTRA cannot write to the folder of \(places). Make sure that it is there and can be changed, then try again."
            : "ASTRA cannot write to the folders of \(places). Make sure that they are there and can be changed, then try again."
    }

    // MARK: - Errors

    /// The change is saved, or may be: never put the control back, and never
    /// offer to do it again before it is finished.
    static func mayBeSaved(_ error: Error) -> Bool {
        if PluginOperationProblem.preventsRollback(error) { return true }
        return (error as? CapabilityActivationDisabler.Problem)?.operationID != nil
    }

    /// One plain sentence for a page.
    static func message(for error: Error) -> String {
        if mayBeSaved(error) {
            return "The change is saved, or may be. ASTRA has to finish it before you change this again."
        }
        switch error {
        case PluginOperations.OperationError.pendingEdits, ConnectorCredentialEditor.Failure.pendingEdits,
             CapabilityActivationDisabler.Problem.pendingEdits:
            return "Save or discard your open edits first."
        case PluginOperations.OperationError.updateRequired:
            return CapabilityConnectionError.updateFirst.localizedDescription
        case PluginOperations.OperationError.workspaceChanged, ConnectorCredentialEditor.Failure.changedAccount,
             ConnectorCredentialGenerationTransaction.Failure.changedAccount, CapabilityActivationDisabler.Problem.changedWorkspace:
            return "This changed meanwhile. Try again."
        case ConnectorCredentialEditor.Failure.otherChangePending, ConnectorCredentialEditor.Failure.unreadableChanges,
             CapabilityActivationDisabler.Problem.recoveryRequired:
            return CapabilityConnectionError.finishFirst.localizedDescription
        case PluginSourceStoreError.libraryBusy, PluginSourceStoreError.pluginBusy, CapabilityActivationDisabler.Problem.libraryBusy:
            return "Another change is in progress. Try again in a moment."
        default:
            return error.localizedDescription
        }
    }

    // MARK: - Private

    /// The definition this Mac has, which is what an Add writes back.
    private func installed(_ package: PluginPackage) -> PluginPackage {
        library.installedPackage(id: package.id) ?? package
    }

    private func addHere(
        _ package: PluginPackage, _ workspace: Workspace, _ modelContext: ModelContext, _ approvalStore: CapabilityApprovalStore,
        _ traceID: String, _ connections: CapabilityInstaller.ConnectionChoice?
    ) throws {
        _ = try addInContext(package, workspace: workspace, modelContext: modelContext,
            policyContext: PluginCatalogApprovalState.policyContext(workspace: workspace, approvalRecords: approvalStore.records()),
            approvalStore: approvalStore, traceID: traceID, connections: connections)
    }

    private func change(
        _ workspace: Workspace, modelContext: ModelContext, operation: String, connection: UUID? = nil,
        traceID: String = AuditTrace.make("capability-change"), _ body: (Workspace, ModelContext) throws -> Void
    ) throws {
        var fields = ["source": "capability_pages", "operation": operation, "workspace_id": workspace.id.uuidString, "trace_id": traceID]
        if let connection { fields["connector_id"] = connection.uuidString }
        let id = workspace.id
        try audited(fields, event: .workspace(id)) {
            try PluginAddContext.perform(workspace: workspace, context: modelContext) { target, context in
                try requireNothingPending([id], modelContext: context)
                try body(target, context)
            }
        }
    }

    /// The last check goes with what it was about, also when that may be saved.
    private func forgettingCheck(of connection: UUID, _ body: () throws -> Void) throws {
        do { try body() } catch {
            if Self.mayBeSaved(error) { CapabilityConnectionCheckStore.shared.forget(connection) }
            throw error
        }
        CapabilityConnectionCheckStore.shared.forget(connection)
    }

    private func change(
        _ connection: UUID, modelContext: ModelContext, operation: String, _ body: (Connector, ModelContext) throws -> Void
    ) throws {
        let fields = ["source": "capability_pages", "operation": operation, "connector_id": connection.uuidString]
        try audited(fields, event: .global) {
            try PluginAddContext.perform(account: connection, context: modelContext) { account, context in
                try requireNothingPending(try ConnectorCredentialEditor.workspaceScope(of: account, modelContext: context), modelContext: context)
                try body(account, context)
            }
        }
    }

    /// An earlier change that is not finished is not this one: reported as
    /// itself, a page would believe that this one was saved.
    private func requireNothingPending(_ workspaceIDs: Set<UUID>, modelContext: ModelContext) throws {
        do { try ConnectorCredentialEditor.requireReady(workspaceIDs, modelContext: modelContext) }
        catch is PluginOperationProblem { throw CapabilityConnectionError.finishFirst }
    }

    private func audited(_ fields: [String: String], event: CapabilityCatalogPersistenceChange, _ body: () throws -> Void) throws {
        do {
            try body()
            AppLogger.audit(.connectorUpdated, category: "Capabilities", fields: fields.merging(["result": "saved"]) { _, new in new })
            // The save announced itself while the window's own context may
            // still have been behind; now it shows what was saved.
            CapabilityCatalogPersistenceEvents.post(event)
        } catch {
            AppLogger.audit(.connectorUpdated, category: "Capabilities", fields: fields.merging([
                "result": Self.mayBeSaved(error) ? "may_be_saved" : "failed", "error_type": String(describing: type(of: error))
            ]) { _, new in new }, level: .error)
            if Self.mayBeSaved(error) { CapabilityCatalogPersistenceEvents.post(event) }
            throw error
        }
    }
}

struct CapabilityConnectionRemovalEffects: Equatable, Sendable {
    let hasKeys: Bool
    /// By the ID of the capability, the names of the workspaces.
    let turnsOff: [String: [String]]
}

extension CapabilityInstaller.ConnectionChoice {
    @MainActor
    static func turningOn(_ connection: UUID, of package: PluginPackage) -> Self { PluginOperations.turningOn(connection, of: package) }
    @MainActor
    static func adding(_ new: PluginOperations.NewConnection) -> Self { PluginOperations.adding(new) }
}
