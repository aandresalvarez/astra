import Foundation
import SwiftData
import ASTRACore
import ASTRAModels
import ASTRACore

/// How `.astra-workspace.json` carries a workspace's plugin activations.
///
/// Besides the plugin ID and version, each entry keeps what the activation
/// owns for the workspace: its non-secret settings, the components the person
/// replaced with an authored row, which connector rows are the accounts of
/// each connector component, the components of the definition it was last
/// reconciled against, and which secret settings it stored. Launch recovery restores all of it; a file
/// the user picks restores it only for components the installed plugin still
/// declares, against the rows the import itself created.
extension WorkspaceConfigManager {
    public struct InstalledPluginRef: Codable, Sendable {
        public init(
            id: String,
            version: String,
            name: String? = nil,
            settings: [String: String]? = nil,
            overriddenComponentIDs: [String]? = nil,
            overridingRowIDs: [String]? = nil,
            accounts: [PluginAccountRef]? = nil,
            activationID: String? = nil,
            knownComponentIDs: [String]? = nil,
            credentialComponentIDs: [String]? = nil,
            secretSettingKeys: [String]? = nil,
            credentialRecoveryEvidence: PluginCredentialRecoveryEvidence? = nil,
            namespaceSeed: String? = nil,
            credentialNamespaceSeed: String? = nil,
            digest: String? = nil,
            templateDigests: [String]? = nil,
            awaitingUpdate: Bool? = nil,
            source: String? = nil
        ) {
            self.id = id
            self.activationID = activationID
            self.version = version
            self.name = name
            self.settings = settings
            self.overriddenComponentIDs = overriddenComponentIDs
            self.overridingRowIDs = overridingRowIDs
            self.accounts = accounts
            self.knownComponentIDs = knownComponentIDs
            self.credentialComponentIDs = credentialComponentIDs
            self.secretSettingKeys = secretSettingKeys
            self.credentialRecoveryEvidence = credentialRecoveryEvidence
            self.namespaceSeed = namespaceSeed
            self.credentialNamespaceSeed = credentialNamespaceSeed
            self.digest = digest
            self.templateDigests = templateDigests
            self.awaitingUpdate = awaitingUpdate
            self.source = source
        }

        public var id: String
        public var version: String
        public var name: String?
        /// Non-secret settings keyed `componentID#KEY`.
        public var settings: [String: String]?
        public var overriddenComponentIDs: [String]?
        public var overridingRowIDs: [String]?
        public var accounts: [PluginAccountRef]?
        /// The activation's own ID. Restored only from the workspace's own
        /// mirror.
        public var activationID: String?
        /// The components of the definition the activation was last
        /// reconciled against, so an Update after recovery still knows which
        /// ones it drops.
        public var knownComponentIDs: [String]?
        /// Derived component inventory for cleanup. An empty array still needs
        /// a matching accepted definition and consistent markers to prove no
        /// namespaces; nil is unknown. This cleanup projection never becomes
        /// accepted component history or proof that a legacy marker list was known.
        public var credentialComponentIDs: [String]?
        /// The secret settings (`componentID#KEY`) the activation stored in
        /// the Keychain. The values themselves are never in the file.
        public var secretSettingKeys: [String]?
        /// Derived from durable recovery facts, never from component history.
        public var credentialRecoveryEvidence: PluginCredentialRecoveryEvidence?
        /// The activation's namespace seed; restored only from the
        /// workspace's own mirror.
        public var namespaceSeed: String?
        public var credentialNamespaceSeed: String?
        /// The approval digest of the definition the workspace accepted. A
        /// chosen file's activation stays off, with none of its details,
        /// unless this matches the installed copy (`CapabilityImportVerifier`).
        public var digest: String?
        /// The template rows' content digests (`componentID#digest`). Restored
        /// only from the workspace's own mirror, whose rows keep their stamps.
        public var templateDigests: [String]?
        /// Whether an automatic reconcile held the activation back from its
        /// library definition; restored only from the workspace's own mirror.
        public var awaitingUpdate: Bool?
        /// Where the copy `digest` names came from when the mirror was
        /// written: `plugin-source:<id>` for a plugin source (its ID hashes
        /// the full location, so it also fixes the kind), nil for a local
        /// copy, as in a file written before sources. A chosen file's
        /// activation is accepted only where the installed copy has the same
        /// source (`CapabilityImportVerifier.installedSources`).
        public var source: String?

        /// Cleanup and recovery must evaluate the source record identically,
        /// before filtering fields into the installed runtime graph.
        public func credentialReferences() -> PluginCredentialMetadataPolicy.References? {
            let evidence = credentialRecoveryEvidence.flatMap {
                $0.appliesTo(namespaceSeed: namespaceSeed ?? "", credentialNamespaceSeed: credentialNamespaceSeed ?? "") ? $0 : nil
            }
            return PluginCredentialMetadataPolicy.references(pluginID: id, version: version, digest: digest,
                knownComponentIDs: knownComponentIDs, credentialComponentIDs: credentialComponentIDs,
                secretSettingKeys: secretSettingKeys, settingKeys: Array((settings ?? [:]).keys),
                overriddenComponentIDs: overriddenComponentIDs, accountComponentIDs: (accounts ?? []).map(\.componentID),
                recoveryEvidence: evidence)
        }
    }

    public struct PluginAccountRef: Codable, Sendable, Equatable {
        public var componentID: String
        public var connectorID: String
        public var isDefault: Bool
        /// When the binding was made, in seconds since the reference date,
        /// unrounded: the oldest binding of a service becomes its default
        /// when the default account goes, across the workspace's plugins,
        /// and the file's ISO-8601 dates keep whole seconds only. Nil in a
        /// file written before it was kept.
        public var boundAt: TimeInterval?
        /// The binding's alias in this workspace (`AccountBinding.alias`);
        /// nil when none, or in a file written before it was kept.
        public var alias: String?

        public init(componentID: String, connectorID: String, isDefault: Bool, boundAt: TimeInterval? = nil, alias: String? = nil) {
            self.componentID = componentID
            self.connectorID = connectorID
            self.isDefault = isDefault
            self.boundAt = boundAt
            self.alias = alias
        }
    }

    /// Every connector row bound as an account to one of the workspace's
    /// activations, shared ones included, so the mirror can rebind them.
    static func boundAccounts(of workspace: Workspace) -> [Connector] {
        WorkspaceCapabilityActivation.activations(of: workspace)
            .flatMap(\.bindings)
            .filter { !$0.isDeleted }
            .compactMap(\.account)
    }

    /// Shared rows an activation names as a component's override, so the
    /// mirror carries them even when nothing else enables them (an edited
    /// shared row kept while its plugin was off), and those a removed one
    /// named: `retiredPlugins` carries only their IDs, and recovery could
    /// not recreate the row an Add puts back as the override.
    static func overridingRows<Row: PersistentModel>(of workspace: Workspace, among rows: [Row]) -> [Row] where Row.ID == UUID {
        let ids = WorkspaceCapabilityActivation.overridingRowIDs(of: workspace)
        guard !ids.isEmpty else { return [] }
        return rows.filter { ids.contains($0.id) }
    }

    /// `sourceIdentity` answers where the copy an activation recorded came
    /// from (`PluginSourceIdentitySeam` in the export).
    ///
    /// An activation held back from the installed copy's Update
    /// (`awaitingUpdate`) records a digest the copy no longer has, so its
    /// source is the installed copy's (`awaitedSource`): the one whose Update
    /// it awaits. A source can only replace its own copy (T5), so that is
    /// the source of the copy it recorded too.
    static func installedPluginRefs(
        for workspace: Workspace,
        sourceIdentity: (_ pluginID: String, _ digest: String) -> String?,
        awaitedSource: (_ pluginID: String) -> String? = { _ in nil }
    ) -> [InstalledPluginRef] {
        var refs = WorkspaceCapabilityActivation.activations(of: workspace).map { activation in
            let evidence = credentialEvidenceForExport(activation, in: workspace)
            let configuration = PluginLaunchConfiguration.activation(activation)
            let settings = Dictionary(zip(configuration.keys, configuration.values), uniquingKeysWith: { _, last in last })
            // An empty model array also represents unreconciled legacy state.
            // Only a matching definition may turn that absence into proof.
            let inferredInventory = activation.knownComponentIDs.isEmpty
                ? PluginCredentialComponentInventorySeam.componentIDs(pluginID: activation.pluginID,
                    version: activation.recordedVersion, digest: activation.recordedDigest)
                : activation.knownComponentIDs
            let retained = evidence?.retainedComponentIDs ?? []
            let observed = activation.overriddenComponentIDs
                + activation.bindings.filter { !$0.isDeleted }.map(\.componentID)
                + (activation.configKeys + activation.secretSettingKeys).compactMap(PluginActivation.componentID(ofSettingKey:))
            let fallback = Set(retained + observed).sorted()
            let inventory = inferredInventory ?? (fallback.isEmpty ? nil : fallback)
            let credentialComponents = evidence?.isAmbiguous == true ? nil : inventory.map {
                Set($0 + retained + observed).sorted()
            }
            // An existing store may have migrated component history but no
            // evidence record: launch recovery skips its already-saved ID.
            // An empty durable marker array therefore remains unknown, even
            // before the first new export. Only independently proved zero
            // namespaces make that absence an affirmative empty list.
            let secretKeys: [String]? = activation.secretSettingKeys.isEmpty && credentialComponents != [] && evidence?.hasCompleteMarkerList != true
                ? nil : activation.secretSettingKeys
            let accounts = activation.bindings
                .filter { !$0.isDeleted }
                .sorted { $0.createdAt < $1.createdAt }
                .compactMap { binding in
                    binding.account.map {
                        PluginAccountRef(
                            componentID: binding.componentID, connectorID: $0.id.uuidString, isDefault: binding.isDefault,
                            boundAt: binding.createdAt.timeIntervalSinceReferenceDate,
                            alias: binding.alias.isEmpty ? nil : binding.alias
                        )
                    }
                }
            return InstalledPluginRef(
                id: activation.pluginID,
                version: activation.recordedVersion.isEmpty ? "0.0.0" : activation.recordedVersion,
                settings: settings.isEmpty ? nil : settings,
                overriddenComponentIDs: activation.overriddenComponentIDs.isEmpty ? nil : activation.overriddenComponentIDs,
                overridingRowIDs: activation.overridingRowIDs.isEmpty ? nil : activation.overridingRowIDs,
                accounts: accounts.isEmpty ? nil : accounts,
                activationID: activation.id.uuidString,
                knownComponentIDs: activation.knownComponentIDs.isEmpty ? nil : activation.knownComponentIDs,
                credentialComponentIDs: credentialComponents,
                secretSettingKeys: secretKeys,
                credentialRecoveryEvidence: evidence,
                namespaceSeed: activation.namespaceSeed.isEmpty ? nil : activation.namespaceSeed,
                credentialNamespaceSeed: activation.credentialNamespaceSeed.isEmpty ? nil : activation.credentialNamespaceSeed,
                digest: activation.recordedDigest.isEmpty ? nil : activation.recordedDigest,
                templateDigests: activation.templateDigests.isEmpty ? nil : activation.templateDigests,
                awaitingUpdate: activation.awaitingUpdate ? true : nil,
                source: activation.recordedDigest.isEmpty ? nil : sourceIdentity(activation.pluginID, activation.recordedDigest)
                    ?? (activation.awaitingUpdate ? awaitedSource(activation.pluginID) : nil)
            )
        }
        // Pending V19 installations are still authoritative ownership. A
        // bare reference restores an off activation without claiming that
        // this workspace accepted today's definition or any secret settings.
        var seen = Set(refs.map(\.id))
        for entry in WorkspaceCapabilityActivation.pendingLegacyInstallations(in: workspace) where seen.insert(entry.id).inserted {
            refs.append(InstalledPluginRef(id: entry.id, version: entry.version.isEmpty ? "0.0.0" : entry.version))
        }
        return refs
    }

    /// What Remove kept of the workspace's removed activations
    /// (`RetiredPluginActivation`), nil when nothing.
    static func retiredPluginRefs(for workspace: Workspace) -> [RetiredPluginActivation]? {
        let retired = WorkspaceCapabilityActivation.retiredActivations(of: workspace).compactMap { original -> RetiredPluginActivation? in
            var entry = original
            if var evidence = entry.credentialRecoveryEvidence {
                evidence.admittedActivationID = nil
                entry.credentialRecoveryEvidence = evidence.isEmpty ? nil : evidence
            }
            return entry.keepsAnything ? entry : nil
        }
        return retired.isEmpty ? nil : retired
    }

    /// Restores each imported activation's settings, overrides and account
    /// bindings once `apply` has created the activations. Row IDs from the
    /// file resolve through the maps the import built, so a validated import
    /// (fresh row IDs) binds the rows it created, never an unrelated one.
    ///
    /// Returns the projected-skill IDs a validated import re-minted (file ID
    /// → new ID), for the templates and schedules the file names them in.
    /// `fileWorkspaceID` is the workspace the file's IDs were derived from,
    /// which a Duplicate does not keep.
    @MainActor
    @discardableResult
    static func restoreActivationDetails(
        from config: WorkspaceConfig,
        into workspace: Workspace,
        connectorsByID: [String: Connector],
        skillsByID: [String: Skill],
        toolsByID: [String: LocalTool],
        trust: CapabilityImportTrustPolicy,
        fileWorkspaceID: UUID? = nil,
        sessionAccountIDs: Set<String> = [],
        held: [String] = []
    ) -> [String: String] {
        var projectedIDs: [String: String] = [:]
        for ref in config.installedPlugins ?? [] {
            // A chosen file's activation this Mac can't accept yet (its
            // plugin not installed here, or another copy or source of it)
            // keeps its non-secret payload pending, with this import's own
            // rows, until the same digest and source are installed
            // (`PluginPendingImport`). Nothing of it is applied now.
            if case .validate = trust, !isAcceptedCopy(ref, trust: trust), let digest = ref.digest, !digest.isEmpty {
                WorkspaceCapabilityActivation.recordPendingImport(
                    pendingImport(of: ref, digest: digest, connectorsByID: connectorsByID, skillsByID: skillsByID,
                                  toolsByID: toolsByID, sessionAccountIDs: sessionAccountIDs),
                    pluginID: ref.id, in: workspace
                )
            }
            guard let activation = WorkspaceCapabilityActivation.activation(for: ref.id, in: workspace) else { continue }
            // A chosen file may keep the workspace's ID, so every activation
            // it brings, accepted or not, gets its own namespaces: one left
            // off and later added never reads the secrets of the workspace
            // the file replaced.
            if case .validate = trust {
                WorkspaceCapabilityActivation.setNamespaceSeed(UUID().uuidString, on: activation)
                WorkspaceCapabilityActivation.setCredentialNamespaceSeed(UUID().uuidString, on: activation)
            }
            // The file's projected IDs (its workspace, its seed) name the
            // installed definition's components under the fresh seed. Mapped
            // even for an activation the file recorded against another copy:
            // its templates and schedules then name what an Add of the
            // installed copy here projects.
            if case .validate(let verifier) = trust {
                for componentID in verifier.declaredComponentIDs[ref.id] ?? [] {
                    let old = PluginActivation.projectedID(
                        workspaceID: fileWorkspaceID ?? workspace.id, pluginID: ref.id,
                        componentID: componentID, seed: ref.namespaceSeed ?? ""
                    )
                    let new = PluginActivation.projectedID(
                        workspaceID: workspace.id, pluginID: ref.id, componentID: componentID, seed: activation.namespaceSeed
                    )
                    projectedIDs[old.uuidString] = new.uuidString
                }
            }
            // A chosen file's activation for another copy of the plugin than
            // the one installed here (or for an unrecorded one) restores
            // nothing else: `reconcile` already left it off.
            guard isAcceptedCopy(ref, trust: trust) else { continue }
            if let digest = ref.digest, !digest.isEmpty {
                WorkspaceCapabilityActivation.recordAccepted(
                    pluginID: ref.id, version: activation.recordedVersion, digest: digest, in: workspace
                )
            }
            let declared: Set<String>?
            if case .validate(let verifier) = trust {
                declared = verifier.declaredComponentIDs[ref.id] ?? []
            } else {
                if let seed = ref.namespaceSeed, !seed.isEmpty {
                    WorkspaceCapabilityActivation.setNamespaceSeed(seed, on: activation)
                }
                WorkspaceCapabilityActivation.setCredentialNamespaceSeed(ref.credentialNamespaceSeed ?? "", on: activation)
                WorkspaceCapabilityActivation.setTemplateDigests(entries: ref.templateDigests ?? [], on: activation)
                WorkspaceCapabilityActivation.setAwaitingUpdate(ref.awaitingUpdate ?? false, on: activation)
                declared = nil
                // The workspace's own mirror keeps the activation's identity,
                // so its secret settings resolve again. A chosen file never
                // does: a copy imported next to its original would share them.
                if let id = ref.activationID.flatMap(UUID.init(uuidString:)),
                   !workspace.pluginActivations.contains(where: { $0.id == id }) {
                    activation.id = id
                }
            }
            func allowed(_ componentID: String) -> Bool { declared?.contains(componentID) ?? true }

            if declared == nil {
                // The own mirror is authoritative even where its settings or
                // account rows cannot be restored. Preserve the evidence,
                // without values, before those loops filter it out.
                let keys = Set(Array((ref.settings ?? [:]).keys) + (ref.secretSettingKeys ?? []))
                let represented = Set((ref.knownComponentIDs ?? []) + (ref.overriddenComponentIDs ?? [])
                    + keys.compactMap(PluginActivation.componentID(ofSettingKey:))
                    + (ref.accounts ?? []).filter { connectorsByID[$0.connectorID] != nil }.map(\.componentID))
                WorkspaceCapabilityActivation.preserveCredentialRecoveryEvidence(credentialEvidence(from: ref,
                    activation: activation, representedComponents: represented, representedKeys: keys,
                    connectorIDs: Set(connectorsByID.keys)), on: activation)
            }

            func allowedSetting(_ key: String) -> Bool {
                PluginActivation.componentID(ofSettingKey: key).map(allowed) ?? false
            }
            for (key, value) in importedSettings(ref.settings ?? [:], connectorsByID: connectorsByID)
                .sorted(by: { $0.key < $1.key }) where allowedSetting(key) {
                WorkspaceCapabilityActivation.setConfigValue(value, forKey: key, on: activation)
            }
            // A chosen file's activation has fresh namespaces: no secret is
            // carried over, so none is recorded.
            for key in declared == nil ? ref.secretSettingKeys ?? [] : [] {
                WorkspaceCapabilityActivation.setSecretRecorded(true, forKey: key, on: activation)
            }
            // A chosen file's history is limited to what the installed
            // definition declares; a missing one is seeded at launch from the
            // library (`PluginActivationMigration`).
            let known = (ref.knownComponentIDs ?? []).filter(allowed)
            if !known.isEmpty {
                WorkspaceCapabilityActivation.setKnownComponents(activation.knownComponentIDs + known, on: activation)
            }
            let overridden = ref.overriddenComponentIDs ?? []
            let rows = ref.overridingRowIDs ?? []
            for (index, componentID) in overridden.enumerated() where allowed(componentID) {
                let fileRowID = index < rows.count ? rows[index] : ""
                // The workspace's own mirror may name a shared row it did not
                // export (an override for a plugin that is off): it is still
                // in this store under the same ID.
                let row: UUID?
                if declared == nil {
                    row = skillsByID[fileRowID]?.id ?? toolsByID[fileRowID]?.id ?? UUID(uuidString: fileRowID)
                } else if componentID.hasPrefix("skill:"), let skill = skillsByID[fileRowID] {
                    row = skill.id
                } else if componentID.hasPrefix("tool:"), let tool = toolsByID[fileRowID] {
                    row = tool.id
                } else { continue }
                WorkspaceCapabilityActivation.setOverridden(true, componentID: componentID, rowID: row, on: activation)
            }
            for account in ref.accounts ?? [] where allowed(account.componentID) {
                guard let connector = connectorsByID[account.connectorID] else { continue }
                // A chosen file binds only a row it created (or this import
                // did, for a shared account), for the component's own service.
                if case .validate(let verifier) = trust, !verifier.acceptsAccount(
                    connector, componentID: account.componentID, pluginID: ref.id,
                    createdByImport: sessionAccountIDs.contains(connector.id.uuidString)
                ) { continue }
                WorkspaceCapabilityActivation.bind(
                    connector,
                    toComponent: account.componentID,
                    of: activation,
                    isDefault: account.isDefault,
                    createdAt: account.boundAt.map(Date.init(timeIntervalSinceReferenceDate:)),
                    // The workspace's own mirror keeps the name it knew the
                    // account by; a chosen file's account is a new row.
                    alias: declared == nil ? account.alias : nil
                )
            }
        }
        // What a Remove kept comes back only from the workspace's own mirror:
        // a chosen file's seeds and row IDs are this workspace's no longer.
        if case .preserveRecordedState = trust, let retired = config.retiredPlugins {
            WorkspaceCapabilityActivation.restoreRetired(retired, to: workspace)
        }
        // An activation the workspace's own mirror recorded for a copy from
        // another source than the one installed (`heldOnRecovery`) waits as a
        // pending import, restored once the installed copy is from the
        // recorded source again; recorded after the retired entries, which
        // would replace it.
        for ref in config.installedPlugins ?? [] where held.contains(ref.id) {
            var pending = pendingImport(of: ref, digest: ref.digest ?? "", connectorsByID: connectorsByID, skillsByID: skillsByID,
                                        toolsByID: toolsByID, sessionAccountIDs: sessionAccountIDs)
            pending.recovered = true
            WorkspaceCapabilityActivation.recordPendingImport(pending, pluginID: ref.id, in: workspace)
        }
        // The import turned on every shared row it read, the overrides the
        // mirror carries only so they can be named again included.
        WorkspaceCapabilityActivation.takeOverridesOffSharedLists(in: workspace)
        // So did a shared account it carries only because a binding names it.
        WorkspaceCapabilityActivation.takeBindingOnlyAccountsOffSharedList(
            in: workspace, listed: listedSharedAccountIDs(of: config, connectorsByID: connectorsByID)
        )
        return projectedIDs
    }

    /// A setting about one account has the account's ID at the end of its key:
    /// that it is off, and its projects (`ConnectionSwitch`). A chosen file's
    /// accounts get new IDs, so the key gets the ID of the row the import has
    /// for it. Every other key stays as the file has it.
    static func importedSettings(_ settings: [String: String], connectorsByID: [String: Connector]) -> [String: String] {
        Dictionary(settings.sorted { $0.key < $1.key }.map { key, value -> (String, String) in
            guard let end = key.lastIndex(of: "_"),
                  let row = connectorsByID[String(key[key.index(after: end)...])] else { return (key, value) }
            return ("\(key[...end])\(row.id.uuidString)", value)
        }, uniquingKeysWith: { first, _ in first })
    }

    /// The rows the mirror's own shared list names, by their ID here.
    static func listedSharedAccountIDs(of config: WorkspaceConfig, connectorsByID: [String: Connector]) -> Set<String> {
        Set(requestedActivation(from: config).globalConnectorIDs.map { connectorsByID[$0]?.id.uuidString ?? $0 })
    }

    /// `ref`'s payload in this workspace's terms: the rows the import created
    /// for the file's override rows and accounts (a row the file named but
    /// the import didn't create is left out), and no secret.
    static func pendingImport(
        of ref: InstalledPluginRef,
        digest: String,
        connectorsByID: [String: Connector],
        skillsByID: [String: Skill],
        toolsByID: [String: LocalTool],
        sessionAccountIDs: Set<String>
    ) -> RetiredPluginActivation.PendingImport {
        let overridden = ref.overriddenComponentIDs ?? []
        let rows = ref.overridingRowIDs ?? []
        let overrides: [(String, String)] = overridden.enumerated().compactMap { index, componentID in
            let fileRowID = index < rows.count ? rows[index] : ""
            guard let row = skillsByID[fileRowID]?.id ?? toolsByID[fileRowID]?.id else { return nil }
            return (componentID, row.uuidString)
        }
        let accounts = (ref.accounts ?? []).compactMap { account -> RetiredPluginActivation.PendingImport.Account? in
            guard let connector = connectorsByID[account.connectorID] else { return nil }
            let created = sessionAccountIDs.contains(connector.id.uuidString)
            guard created || !connector.isGlobal else { return nil }
            return .init(
                componentID: account.componentID, connectorID: connector.id.uuidString, isDefault: account.isDefault,
                boundAt: account.boundAt, createdByImport: created ? true : nil
            )
        }
        return RetiredPluginActivation.PendingImport(
            digest: digest,
            source: ref.source,
            settings: ref.settings.map { importedSettings($0, connectorsByID: connectorsByID) },
            overriddenComponentIDs: overrides.isEmpty ? nil : overrides.map(\.0),
            overridingRowIDs: overrides.isEmpty ? nil : overrides.map(\.1),
            accounts: accounts.isEmpty ? nil : accounts,
            knownComponentIDs: ref.knownComponentIDs
        )
    }

    /// Writes `workspace`'s mirror now, on this thread, registering its
    /// folder as `autoExport` does and dropping the writes still queued for
    /// it (they hold older snapshots). For a change whose next step must not
    /// run while the mirror still says otherwise: the V20 migration rewrites
    /// every mirror before it cleans the namespaces a V19 mirror's rows
    /// name. False when a mirror was due and could not be written.
    @MainActor
    @discardableResult
    public static func exportMirrorNow(workspace: Workspace, modelContext: ModelContext) -> Bool {
        guard !WorkspacePersistenceCoordinator.shouldSkipAutoExport() else { return true }
        let target = autoExportTarget(for: workspace.primaryPath)
        guard let url = target.url else {
            // An unset folder has no filesystem mirror. A configured folder
            // that is missing or unwritable still owes one; do not let a
            // failed target authorize cleanup or complete an operation.
            guard target.reason != "primary_path_empty" else { return true }
            AuditLoggingSeam.required.audit(.workspaceExported, category: "Persistence", fields: [
                "result": "mirror_target_unavailable", "reason": target.reason,
                "workspace_id": workspace.id.uuidString
            ], level: .warning)
            return false
        }
        guard WorkspaceMirrorRegistry(for: modelContext)?.register([workspace.primaryPath]) ?? true else { return false }
        WorkspaceAutoExportGate.shared.retire(workspaceID: workspace.id.uuidString)
        let didExport = exportToFileResult(workspace: workspace, modelContext: modelContext, url: url).didExport
        if didExport {
            WorkspacePersistenceCoordinator.settleWaitingSavedExport(workspace: workspace, modelContext: modelContext)
        } else {
            WorkspacePersistenceCoordinator.rearmPendingSavedExport(workspaceID: workspace.id)
        }
        return didExport
    }

    /// Rewrites each of `workspaces`' mirrors now (`exportMirrorNow`), the
    /// rest too after one fails. True when every one was written.
    @MainActor
    public static func exportMirrorsNow(_ workspaces: [Workspace], modelContext: ModelContext) -> Bool {
        var seen = Set<UUID>()
        return workspaces.filter { seen.insert($0.id).inserted }.reduce(true) { written, workspace in
            exportMirrorNow(workspace: workspace, modelContext: modelContext) && written
        }
    }

    /// Workspaces whose mirrors may carry these accounts: current export
    /// scope plus attachments an older exporter wrote through selected skills.
    /// Cleanup must still rewrite those legacy mirrors after visibility narrows;
    /// this reachability grants no runtime or new-export access.
    /// Throws when the shared rows can't be read: an answer missing a
    /// workspace would let a destructive caller leave its mirror stale, so
    /// there is no partial answer. `globalRows` stands in for the fetch in
    /// tests.
    @MainActor
    public static func workspacesMirroring(
        accountIDs: Set<UUID>, among workspaces: [Workspace], modelContext: ModelContext,
        globalRows: (() throws -> (skills: [Skill], connectors: [Connector]))? = nil
    ) throws -> [Workspace] {
        guard !accountIDs.isEmpty else { return [] }
        let (globalSkills, globalConnectors) = try (globalRows ?? {
            (try modelContext.fetch(FetchDescriptor<Skill>(predicate: #Predicate { $0.isGlobal })),
             try modelContext.fetch(FetchDescriptor<Connector>(predicate: #Predicate { $0.isGlobal })))
        })()
        return workspaces.filter { workspace in
            guard !workspace.isDeleted else { return false }
            let skills = skillsForExport(workspace: workspace, globalSkills: globalSkills)
            let legacyAttachment = skills.contains { skill in
                skill.connectors.contains { !$0.isDeleted && accountIDs.contains($0.id) }
            }
            return legacyAttachment || connectorsForExport(
                workspace: workspace, skills: skills, globalConnectors: globalConnectors
            ).contains { accountIDs.contains($0.id) }
        }
    }
}
