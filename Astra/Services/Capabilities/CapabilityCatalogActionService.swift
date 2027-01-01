import Foundation
import SwiftData
import ASTRACore
import ASTRAModels

struct CapabilityCatalogCreateActionResult {
    var package: PluginPackage
    var approvalRecordChanged: Bool
    var installedPackage: PluginPackage?
}

/// A plugin needs an account ASTRA has no sign-in flow for.
enum CapabilityAccountSetupError: Error, Equatable, LocalizedError {
    case unsupportedProvider(account: String, provider: String?)

    var errorDescription: String? {
        switch self {
        case .unsupportedProvider(let account, let provider):
            let named = provider.map { " (\($0))" } ?? ""
            return "This plugin needs \(account)\(named), and ASTRA can't connect that kind of account yet."
        }
    }
}

@MainActor
struct CapabilityCatalogActionService {
    /// Required OAuth accounts have no setup flow after the old OAuth stack
    /// was retired. Refuse them explicitly; optional accounts do not block
    /// the plugin's independent features. There is no sign-in route to return.
    static func validateAccountSupport(for package: PluginPackage) throws {
        if let unsupported = package.setupRequirements.first(where: { $0.kind == .oauthAccount && $0.required }) {
            throw CapabilityAccountSetupError.unsupportedProvider(account: unsupported.displayName, provider: unsupported.provider)
        }
    }

    let installer: CapabilityInstaller
    let creationService: CapabilityPackageCreationService
    let uninstaller: CapabilityUninstaller
    let library: CapabilityLibrary
    /// Where source-installed plugins record their source (R5).
    let sourceStore: PluginSourceStore

    init(
        library: CapabilityLibrary = CapabilityLibrary(),
        appVersion: SemanticVersion = SemanticVersion(string: AppBuildInfo.current.version) ?? SemanticVersion(0, 0, 0),
        sourceStore: PluginSourceStore = PluginSourceStore()
    ) {
        self.installer = CapabilityInstaller(library: library, appVersion: appVersion, sourceStore: sourceStore)
        self.creationService = CapabilityPackageCreationService(library: library, appVersion: appVersion, sourceStore: sourceStore)
        self.uninstaller = CapabilityUninstaller(library: library, sourceStore: sourceStore)
        self.library = library
        self.sourceStore = sourceStore
    }

    /// Writes the package's shareable source JSON to `url`. The exported
    /// form resets governance to draft, so a recipient's import always goes
    /// through their own review — sharing a capability never shares its
    /// approval.
    @discardableResult
    func exportSource(_ package: PluginPackage, to url: URL) throws -> URL {
        let destination = try CapabilityPackageSourceExporter().export(package, to: url)
        AppLogger.audit(.workspaceExported, category: "Capabilities", fields: [
            "source": "capability_source_export",
            "package_id": package.id,
            "package_version": package.version
        ])
        return destination
    }

    @discardableResult
    func enable(
        _ package: PluginPackage,
        workspace: Workspace,
        modelContext: ModelContext,
        credentialInputs: [String: String] = [:],
        configInputs: [String: String] = [:],
        baseURLOverrides: [String: String] = [:],
        allowCredentialUserInteraction: Bool = false,
        policyContext: CapabilityCatalogPolicyContext,
        source: String,
        traceID: String,
        approvalStore: CapabilityApprovalStore = CapabilityApprovalStore(),
        pendingApproval: CapabilityApprovalRecord? = nil,
        mutationPermit: PluginMutationScope.Permit? = nil,
        connections: CapabilityInstaller.ConnectionChoice? = nil
    ) throws -> CapabilityInstaller.InstallationResult {
        do {
            // Every enable path (the legacy catalog's install sheets and
            // Configure included) refuses a required account ASTRA can't
            // sign in to, not only Plugins Add.
            try Self.validateAccountSupport(for: package)
            let result = try installer.install(
                package,
                into: workspace,
                modelContext: modelContext,
                credentialInputs: credentialInputs,
                configInputs: configInputs,
                baseURLOverrides: baseURLOverrides,
                allowCredentialUserInteraction: allowCredentialUserInteraction,
                policyContext: policyContext,
                traceID: traceID, approvalStore: approvalStore, pendingApproval: pendingApproval, mutationPermit: mutationPermit,
                connections: connections
            )
            CapabilityCatalogPersistenceEvents.post(.workspace(workspace.id))
            return result
        } catch {
            AppLogger.audit(.capabilityEnableFailed, category: "Capabilities", fields: failureFields(
                package: package,
                workspace: workspace,
                source: source,
                traceID: traceID,
                error: error
            ), level: .error)
            throw error
        }
    }

    func create(
        _ package: PluginPackage,
        enableHere: Bool,
        sourceURL: URL?,
        workspace: Workspace,
        modelContext: ModelContext,
        policyContext: CapabilityCatalogPolicyContext,
        allowCredentialUserInteraction: Bool = false,
        traceID: String
    ) throws -> CapabilityCatalogCreateActionResult {
        let source = enableHere ? "create_and_enable" : "create_install_only"
        do {
            let result = try creationService.create(
                package, enableHere: enableHere, sourceURL: sourceURL, workspace: workspace,
                modelContext: modelContext, allowCredentialUserInteraction: allowCredentialUserInteraction,
                policyContext: policyContext, traceID: traceID
            )
            // Creation always changes the global library. The creation service
            // owns that event; this additional scoped event represents only
            // the optional workspace enablement.
            if enableHere {
                CapabilityCatalogPersistenceEvents.post(.workspace(workspace.id))
            }
            return CapabilityCatalogCreateActionResult(
                package: result.package,
                approvalRecordChanged: result.approvalRecord != nil,
                installedPackage: enableHere ? result.package : nil
            )
        } catch {
            AppLogger.audit(.capabilityEnableFailed, category: "Capabilities", fields: failureFields(
                package: package,
                workspace: workspace,
                source: source,
                traceID: traceID,
                sourceURL: sourceURL,
                error: error
            ), level: .error)
            throw error
        }
    }

    @discardableResult
    func remove(
        _ package: PluginPackage,
        modelContext: ModelContext,
        confirmedScope: PluginRemovalScope? = nil
    ) throws -> CapabilityUninstaller.RemovalResult {
        try sourceStore.exclusively(pluginID: package.id) {
            try PluginSourceDefinitionOperation(library: library, store: sourceStore).removing(
                pluginID: package.id, modelContext: modelContext, confirmedScope: confirmedScope) {
                try uninstaller.remove(package, modelContext: modelContext, operation: $0, confirmedScope: confirmedScope)
            }
        }
    }

    /// Captures what the review UI presents; later approval cannot silently
    /// substitute a newer draft from another window.
    func reviewStaged(id: String) throws -> PluginStagedReview {
        try PluginStagedReview.capture(id: id, library: library)
    }

    @discardableResult
    func approveStaged(
        _ review: PluginStagedReview,
        modelContext: ModelContext,
        approvalStore: CapabilityApprovalStore = CapabilityApprovalStore(),
        approvedBy: String = "ASTRA local admin"
    ) throws -> PluginPackage {
        // Staged approval changes the shared library, so keep the source
        // store's global serialization around the durable commit boundary.
        try sourceStore.exclusively(pluginID: review.id) {
            try PluginSourceDefinitionOperation(library: library, store: sourceStore).approve(review,
                modelContext: modelContext, approvalStore: approvalStore, approvedBy: approvedBy)
        }
    }

    /// Drops a staged draft: the approved copy stays what it was.
    func discardStaged(_ review: PluginStagedReview, modelContext: ModelContext) throws {
        try sourceStore.exclusively(pluginID: review.id) {
            try PluginSourceDefinitionOperation(library: library, store: sourceStore).discard(review, modelContext: modelContext)
        }
    }

    /// Remove for a plugin the library no longer has a readable entry for.
    @discardableResult
    func forgetMissing(pluginID: String, modelContext: ModelContext, confirmedScope: PluginRemovalScope? = nil) throws -> CapabilityUninstaller.RemovalResult {
        try sourceStore.exclusively(pluginID: pluginID) {
            try PluginSourceDefinitionOperation(library: library, store: sourceStore).removing(
                pluginID: pluginID, modelContext: modelContext, confirmedScope: confirmedScope) {
                try uninstaller.forgetMissing(pluginID: pluginID, modelContext: modelContext, operation: $0, confirmedScope: confirmedScope)
            }
        }
    }

    /// Plugins 2.0 one-step Add: install, approve and enable in this workspace.
    /// When the policy holds the package for review, the person adding it is
    /// the reviewer, so the approval record is written first and the enable
    /// runs against it. Connector sign-ins are left for later: adding never
    /// asks for credentials.
    @discardableResult
    func add(
        _ package: PluginPackage,
        workspace: Workspace,
        modelContext: ModelContext,
        policyContext: CapabilityCatalogPolicyContext,
        approvalStore: CapabilityApprovalStore = CapabilityApprovalStore(),
        traceID: String
    ) throws -> CapabilityInstaller.InstallationResult {
        do {
            return try PluginAddContext.perform(workspace: workspace, context: modelContext) { target, owned in
                try addInContext(package, workspace: target, modelContext: owned, policyContext: policyContext,
                    approvalStore: approvalStore, traceID: traceID)
            }
        } catch {
            AppLogger.audit(.capabilityEnableFailed, category: "Capabilities", fields: failureFields(
                package: package, workspace: workspace, source: "plugins_add_admission", traceID: traceID, error: error
            ), level: .error)
            throw error
        }
    }

    /// `connections`: turning on one connection of a capability that is off is
    /// an Add too, with its accounts chosen.
    func addInContext(_ package: PluginPackage, workspace: Workspace, modelContext: ModelContext,
        policyContext: CapabilityCatalogPolicyContext, approvalStore: CapabilityApprovalStore,
        traceID: String, connections: CapabilityInstaller.ConnectionChoice? = nil) throws -> CapabilityInstaller.InstallationResult {
        return try PluginMutationScope.perform(pluginID: package.id, library: library, store: sourceStore,
            modelContext: modelContext, approvals: approvalStore) { permit in
            try Self.validateAccountSupport(for: package)
            let stored = PluginInstallationTransaction.reviewedPackage(package)
            let pending = try CapabilityApprovalGrant.pendingRecord(for: stored, context: policyContext,
                approvedBy: "user", reviewNotes: "Added in Plugins.")
            var context = policyContext
            if let pending { context.approvalRecords.append(pending) }
            do {
                let result = try enable(stored, workspace: workspace, modelContext: modelContext,
                    policyContext: context, source: "plugins_add", traceID: traceID,
                    approvalStore: approvalStore, pendingApproval: pending, mutationPermit: permit, connections: connections)
                if let pending { auditAddedApproval(pending, workspace: workspace, traceID: traceID) }
                return result
            } catch {
                if let pending, let problem = error as? PluginOperationProblem,
                   (try? PluginOperationCommit.read(problem.operationID, container: modelContext.container)) != nil,
                   approvalStore.records().contains(pending) {
                    auditAddedApproval(pending, workspace: workspace, traceID: traceID)
                }
                throw error
            }
        }
    }

    private func auditAddedApproval(_ record: CapabilityApprovalRecord, workspace: Workspace, traceID: String) {
        AppLogger.audit(.capabilityApprovalChanged, category: "Capabilities", fields: [
            "source": "plugins_add", "trace_id": traceID, "package_id": record.packageID,
            "package_version": record.packageVersion, "status": record.status.rawValue,
            "workspace_id": workspace.id.uuidString, "digest_prefix": String(record.sourceDigest.prefix(12))
        ])
    }

    /// An explicit approval independent of installation (legacy review UI).
    /// Add/Create instead prepare their approval in the file transaction.
    func grantPendingApproval(
        for package: PluginPackage,
        workspace: Workspace,
        policyContext: CapabilityCatalogPolicyContext,
        approvalStore: CapabilityApprovalStore = CapabilityApprovalStore(),
        source: String,
        traceID: String
    ) throws -> CapabilityCatalogPolicyContext {
        var context = policyContext
        var fields = [
            "source": source,
            "trace_id": traceID,
            "package_id": package.id,
            "package_name": package.name,
            "package_version": package.version,
            "status": CapabilityApprovalStatus.approved.rawValue,
            "workspace_id": workspace.id.uuidString
        ]
        do {
            guard let record = try CapabilityApprovalGrant.pendingRecord(
                for: package,
                context: policyContext,
                approvedBy: "user",
                reviewNotes: "Added in Plugins."
            ) else { return context }
            fields["digest_prefix"] = String(record.sourceDigest.prefix(12))
            let saved = try approvalStore.save(
                package: package,
                status: record.status,
                approvedBy: record.approvedBy,
                reviewNotes: record.reviewNotes,
                approvedAt: record.approvedAt
            )
            context.approvalRecords.append(saved)
            fields["status"] = saved.status.rawValue
            fields["digest_prefix"] = String(saved.sourceDigest.prefix(12))
            AppLogger.audit(.capabilityApprovalChanged, category: "Capabilities", fields: fields)
            return context
        } catch {
            fields["result"] = "failed"
            fields["error_type"] = String(describing: type(of: error))
            AppLogger.audit(.capabilityApprovalChanged, category: "Capabilities", fields: fields, level: .error)
            throw error
        }
    }

    /// Turns a package off in one workspace, leaving it installed and
    /// deleting nothing. A row standing for a standalone skill
    /// (`skill.<uuid>`) has no activation: a shared skill leaves this
    /// workspace's scope, and a workspace's own skill, which has no off state
    /// short of deleting it, is refused (`PluginsSurfacePresentation.offersTurnOff`).
    /// A saved disable is audited like Configure's (`capabilityDisabled`); a
    /// rolled-back one is audited by the disabler.
    @discardableResult
    func disable(
        _ package: PluginPackage,
        workspace: Workspace,
        modelContext: ModelContext,
        traceID: String = AuditTrace.make("capability-disable")
    ) -> CapabilityActivationDisabler.Result {
        guard PluginsSurfacePresentation.offersTurnOff(package) else {
            return CapabilityActivationDisabler.Result(packageID: package.id, persisted: false, problem: .cannotTurnOff)
        }
        let result = CapabilityActivationDisabler().disable(
            package,
            in: workspace,
            modelContext: modelContext,
            library: library, sourceStore: sourceStore)
        if result.persisted {
            AppLogger.audit(.capabilityDisabled, category: "Capabilities", fields: [
                "source": "plugins_turn_off",
                "trace_id": traceID,
                "package_id": package.id,
                "package_name": package.name,
                "package_version": package.version,
                "workspace_id": workspace.id.uuidString,
                "disabled_skills_count": String(result.disabledSkillIDs.count),
                "disabled_connectors_count": String(result.disabledConnectorIDs.count),
                "disabled_tools_count": String(result.disabledToolIDs.count),
                "removed_workspace_skills_count": String(result.removedWorkspaceSkillIDs.count),
                "removed_workspace_connectors_count": String(result.removedWorkspaceConnectorIDs.count),
                "enabled_capability_ids": CapabilityAudit.compactNames(WorkspaceCapabilityActivation.state(of: workspace).capabilityIDs)
            ])
        }
        CapabilityCatalogPersistenceEvents.post(.workspace(workspace.id))
        return result
    }

    /// Read-only presentation of saved/uncertain state receipts. Reopening
    /// Plugins must rediscover recovery from its owner, not a vanished row.
    func pendingStateRecoveries(modelContext: ModelContext) throws -> [PluginStateRecovery.Item] {
        try PluginStateRecovery.pending(modelContext: modelContext)
    }

    func finishStateRecovery(_ id: UUID, modelContext: ModelContext) throws {
        let receipt = try PluginStateRecovery.resume(id, modelContext: modelContext, sourceStore: sourceStore)
        if receipt.workspaceIDs.isEmpty { CapabilityCatalogPersistenceEvents.post(.global) }
        else { for workspaceID in receipt.workspaceIDs { CapabilityCatalogPersistenceEvents.post(.workspace(workspaceID)) } }
    }

    /// Whether the account credential journal refuses this store in a way the
    /// explicit recovery clears. While it does, no plugin can create an
    /// account. One small file read: call from an action, never a view body.
    func credentialEditingNeedsRecovery(modelContext: ModelContext) -> Bool {
        ConnectorCredentialEditor.canRecoverJournal(modelContext: modelContext)
    }

    /// Whether a failed Add stopped at that journal, so the surface can offer
    /// the recovery beside the error instead of naming a button elsewhere.
    func offersCredentialEditingRecovery(after error: Error, modelContext: ModelContext) -> Bool {
        error is ConnectorCredentialGenerationJournal.Failure && credentialEditingNeedsRecovery(modelContext: modelContext)
    }

    /// The person's explicit recovery. It archives the unverifiable journal
    /// and keeps every secret and account row; see `recoverEditing(lease:)`.
    func recoverCredentialEditing(modelContext: ModelContext) throws {
        try ConnectorCredentialEditor.recoverJournal(modelContext: modelContext)
    }

    /// The row's Update: brings every workspace's activations of `package`
    /// to its definition in the library, releasing what it dropped. Only
    /// the definition read back from the library is reconciled against,
    /// never the row's own copy: with none readable, nothing changes.
    func update(_ package: PluginPackage, modelContext: ModelContext) throws {
        guard let definition = library.installedPackages().first(where: { $0.id == package.id }) else {
            throw PluginUpdateService.UpdateError.definitionUnreadable(plugin: package.name)
        }
        // Refused for every workspace if one with an activation of it would
        // refuse this definition, as an import is, before anything changes.
        if let refusal = PluginUpdateService.refusals(for: definition, modelContext: modelContext).first {
            throw refusal
        }
        try PluginUpdateService.reconcileAll(modelContext: modelContext, packages: [definition], mode: .release)
        CapabilityCatalogPersistenceEvents.post(.global)
    }

    /// A plugin skill's setting in one workspace (secret ones to the Keychain).
    func setSetting(
        _ key: String,
        to value: String,
        of skill: PluginSkill,
        package: PluginPackage,
        workspace: Workspace,
        modelContext: ModelContext
    ) throws {
        try PluginOperations.setSetting(key, to: value, of: skill, package: package, in: workspace, modelContext: modelContext)
    }

    /// Re-entry may replace unreadable values in several components together.
    func setSettings(_ changes: [PluginOperations.SettingChange], package: PluginPackage,
                     workspace: Workspace, modelContext: ModelContext) throws {
        try PluginOperations.setSettings(changes, package: package, in: workspace, modelContext: modelContext)
    }

    /// A new account for a connector component, bound in this workspace.
    @discardableResult
    func addAccount(
        for connector: PluginConnector,
        of package: PluginPackage,
        workspace: Workspace,
        modelContext: ModelContext
    ) throws -> Connector {
        let account = try PluginOperations.addAccount(for: connector, of: package, in: workspace, modelContext: modelContext)
        return account
    }

    func makeDefault(
        _ account: Connector,
        componentID: String,
        package: PluginPackage,
        workspace: Workspace,
        modelContext: ModelContext
    ) throws {
        try PluginOperations.makeDefault(account, componentID: componentID, package: package, in: workspace, modelContext: modelContext)
    }

    /// Deletes an account in every workspace, with its credentials.
    func deleteAccount(
        _ account: Connector, confirmedScope: PluginAccountDeletionScope, modelContext: ModelContext
    ) throws {
        try PluginOperations.deleteAccount(account, modelContext: modelContext, confirmedScope: confirmedScope)
        CapabilityCatalogPersistenceEvents.post(.global)
    }

    /// Imports a validated plugin file. A newer version of an installed
    /// plugin is an Update for every workspace (see
    /// `CapabilityPackageImporter.importValidatedPackage`).
    @discardableResult
    func importPlugin(
        _ report: CapabilityPackageValidationReport,
        workspace: Workspace,
        modelContext: ModelContext,
        traceID: String
    ) throws -> CapabilityPackageImportResult {
        guard report.canInstall else {
            AppLogger.audit(.capabilityEnableFailed, category: "Capabilities", fields: CapabilityAudit.importJSONFailureFields(
                report: report, workspace: workspace, traceID: traceID, result: "validation_blocked"
            ), level: .warning)
            throw CapabilityPackageImportError(report: report)
        }
        do {
            guard let package = report.package else { throw CapabilityPackageImportError(report: report) }
            let result = try sourceStore.exclusively(pluginID: package.id) {
                try PluginSourceDefinitionOperation(library: library, store: sourceStore).importPackage(
                    report, sourceID: nil, modelContext: modelContext)
            }
            AppLogger.audit(.capabilityInstalled, category: "Capabilities", fields: [
                "source": "import_json",
                "trace_id": traceID,
                "package_id": result.package.id,
                "package_name": result.package.name,
                "package_version": result.package.version,
                "workspace_id": workspace.id.uuidString
            ])
            return result
        } catch {
            AppLogger.audit(.capabilityEnableFailed, category: "Capabilities", fields: CapabilityAudit.importJSONFailureFields(
                report: report, workspace: workspace, traceID: traceID, result: "import_failed",
                errorType: String(describing: type(of: error))
            ), level: .error)
            throw error
        }
    }

    /// An admin's catalog review of one version (digest) of a plugin.
    func setApprovalStatus(
        _ status: CapabilityApprovalStatus,
        for package: PluginPackage,
        workspace: Workspace,
        approvalStore: CapabilityApprovalStore = CapabilityApprovalStore()
    ) throws {
        let traceID = AuditTrace.make("capability-approval")
        do {
            let record = try approvalStore.save(
                package: package,
                status: status,
                approvedBy: "ASTRA local admin",
                reviewNotes: "Updated from the Plugins review controls."
            )
            AppLogger.audit(.capabilityApprovalChanged, category: "Capabilities", fields: [
                "source": "plugins_review",
                "trace_id": traceID,
                "package_id": package.id,
                "package_version": package.version,
                "status": record.status.rawValue,
                "workspace_id": workspace.id.uuidString,
                "digest_prefix": String(record.sourceDigest.prefix(12))
            ])
        } catch {
            AppLogger.audit(.capabilityApprovalChanged, category: "Capabilities", fields: [
                "source": "plugins_review",
                "trace_id": traceID,
                "package_id": package.id,
                "status": status.rawValue,
                "result": "failed",
                "error_type": String(describing: type(of: error))
            ], level: .error)
            throw error
        }
    }

    /// Turns a shared account on in this workspace: the step an added
    /// plugin's account needs when it exists, shared, but is off here. False
    /// when the save fails; the activation is then undone. Audited like the
    /// Configure toggle (`connectorUpdated`): it grants the workspace the
    /// account's credentials.
    @discardableResult
    func activateSharedConnector(
        _ connector: Connector,
        workspace: Workspace,
        modelContext: ModelContext,
        persist: @MainActor (Workspace?, ModelContext) -> Bool = CapabilityPersistence.defaultPersist
    ) -> Bool {
        guard connector.isGlobal else { return false }
        guard !WorkspaceCapabilityActivation.state(of: workspace).globalConnectorIDs.contains(connector.id.uuidString) else {
            return true
        }
        var fields = [
            "connector_id": connector.id.uuidString,
            "workspace_id": workspace.id.uuidString,
            "source": "plugins_turn_on"
        ]
        let before = WorkspaceCapabilityActivation.snapshot(workspace)
        CapabilitySharing.enableShared(connector, in: workspace)
        guard persist(workspace, modelContext) else {
            WorkspaceCapabilityActivation.restore(before, to: workspace)
            fields["enabled_global"] = "false"
            fields["result"] = "failed"
            AppLogger.audit(.connectorUpdated, category: "Capabilities", fields: fields, level: .error)
            return false
        }
        fields["enabled_global"] = String(
            WorkspaceCapabilityActivation.state(of: workspace).globalConnectorIDs.contains(connector.id.uuidString)
        )
        AppLogger.audit(.connectorUpdated, category: "Capabilities", fields: fields)
        PluginStateMirrors.exportAfterSave(workspace: workspace, accounts: [connector], modelContext: modelContext)
        CapabilityCatalogPersistenceEvents.post(.workspace(workspace.id))
        return true
    }

    private func failureFields(
        package: PluginPackage,
        workspace: Workspace,
        source: String,
        traceID: String,
        sourceURL: URL? = nil,
        error: Error
    ) -> [String: String] {
        var fields = [
            "source": source,
            "trace_id": traceID,
            "package_id": package.id,
            "package_name": package.name,
            "package_version": package.version,
            "workspace_id": workspace.id.uuidString,
            "error_type": String(describing: type(of: error))
        ]
        if let operation = error as? PluginOperations.OperationError {
            switch operation {
            case .pendingEdits: fields["error_reason"] = "pending_edits"
            case .workspaceChanged: fields["error_reason"] = "workspace_changed"
            case .storeUnreadable: fields["error_reason"] = "store_unreadable"
            case .saveFailed: fields["error_reason"] = "save_failed"
            case .notAdded: fields["error_reason"] = "not_added"
            case .updateRequired: fields["error_reason"] = "update_required"
            case .invalidSettings: fields["error_reason"] = "invalid_settings"
            case .secretReadFailed: fields["error_reason"] = "secret_read_failed"
            case .secretSaveFailed: fields["error_reason"] = "secret_save_failed"
            }
        }
        if let sourceURL {
            fields["source_json_path"] = sourceURL.path
        }
        return fields
    }
}
