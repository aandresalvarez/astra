import Foundation
import ASTRACore
import ASTRAModels
import ASTRAPersistence

struct CapabilitySetupCopySummary: Equatable {
    var sourceWorkspaceName: String
    var selectedPackageIDs: Set<String>
    var inputsByPackageID: [String: OnboardingCapabilityInstallationInputs]
    var copiedCredentialCount: Int
    var copiedConfigCount: Int

    var packageCount: Int {
        selectedPackageIDs.count
    }
}

struct CapabilitySetupCopier {
    let secretStore: SecretStore

    init(secretStore: SecretStore = KeychainSecretStore()) {
        self.secretStore = secretStore
    }

    func copyablePackageIDs(from workspace: Workspace) -> Set<String> {
        Set(workspace.enabledCapabilityIDs).intersection(OnboardingCapabilitySetup.installablePackageIDs)
    }

    func copySetup(
        from workspace: Workspace,
        packages: [PluginPackage] = PluginCatalog.builtInPackages,
        globalConnectors: [Connector] = []
    ) -> CapabilitySetupCopySummary {
        let explicitlyEnabledPackageIDs = copyablePackageIDs(from: workspace)
        var packageIDs = Set<String>()
        var inputsByPackageID: [String: OnboardingCapabilityInstallationInputs] = [:]
        var credentialCount = 0
        var configCount = 0

        for package in packages where OnboardingCapabilitySetup.installablePackageIDs.contains(package.id) {
            // Onboarding's form holds one value per field.
            let inputs = PluginSetupInputs.flattened(
                installationInputs(for: package, from: workspace, globalConnectors: globalConnectors),
                for: package.connectors
            )
            guard explicitlyEnabledPackageIDs.contains(package.id) || !inputs.isEmpty else {
                continue
            }

            packageIDs.insert(package.id)
            if !inputs.isEmpty {
                inputsByPackageID[package.id] = inputs
                credentialCount += inputs.credentialInputs.count
                configCount += inputs.configInputs.count + inputs.baseURLOverrides.count
            }
        }

        return CapabilitySetupCopySummary(
            sourceWorkspaceName: workspace.name,
            selectedPackageIDs: packageIDs,
            inputsByPackageID: inputsByPackageID,
            copiedCredentialCount: credentialCount,
            copiedConfigCount: configCount
        )
    }

    /// The setup `workspace` has for `package`, each value keyed by the
    /// connector component it was copied from (`PluginSetupInputs`): two
    /// components declaring one field each keep their own value.
    func installationInputs(
        for package: PluginPackage,
        from workspace: Workspace,
        globalConnectors: [Connector] = []
    ) -> OnboardingCapabilityInstallationInputs {
        var inputs = OnboardingCapabilityInstallationInputs()
        // A setting only a bundled definition keeps plain; any other is
        // copied as the credential it is stored as, never as a skill setting.
        let movedSettings = Set(package.connectors.flatMap { PluginConnectorFieldTrust.settingsStoredAsCredentials(of: $0, in: package) })
        let packageEnvironmentKeys = package.skills.flatMap(\.environmentKeys).filter { !movedSettings.contains($0) }
        // A plugin turned off keeps its bindings so Add can bring them back,
        // not so a copy can: nonempty inputs select the package, which would
        // turn it back on in the new workspace.
        let activation = WorkspaceCapabilityActivation.activation(for: package.id, in: workspace)
        if let activation, !activation.isEnabled { return inputs }

        if let activation {
            for skill in package.skills where PluginRuntimeProjection.packageSkillOwnsSettings(skill, activation: activation) {
                let component = CapabilityResourceOrigin.componentID(for: skill)
                let configuration = activation.configuration(forComponent: component)
                for key in skill.environmentKeys {
                    let scoped = PluginSetupInputs.key(key, component: component)
                    let field = PluginActivation.settingKey(componentID: component, key: key)
                    if activation.secretSettingKeys.contains(field) {
                        let namespace = PluginRuntimeProjection.credentialID(of: activation, componentID: component)
                        if case .value(let value) = secretStore.read(key: key, entityID: KeychainSecretStore.skillEntityID(for: namespace)),
                           !value.isEmpty { inputs.credentialInputs[scoped] = value }
                    } else if !Skill.isSecretEnvironmentKey(key), let value = configuration[key] {
                        inputs.configInputs[scoped] = value
                    }
                }
            }
        }

        for declaredConnector in package.connectors {
            let pluginConnector = PluginConnectorFieldTrust.asStored(declaredConnector, in: package)
            let componentID = pluginConnector.setupComponentID
            func own(_ field: String) -> String { PluginSetupInputs.key(field, component: componentID) }
            let connectors = matchingConnectors(
                for: pluginConnector,
                activation: activation,
                in: workspace,
                globalConnectors: globalConnectors
            )

            for connector in connectors {
                let baseURL = connector.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
                if !baseURL.isEmpty,
                   baseURL != pluginConnector.baseURL.trimmingCharacters(in: .whitespacesAndNewlines) {
                    inputs.baseURLOverrides[componentID] = baseURL
                    for key in packageEnvironmentKeys where Self.shouldMapBaseURL(baseURL, toEnvironmentKey: key, connector: pluginConnector) {
                        inputs.configInputs[own(key)] = baseURL
                    }
                }

                let connectorConfig = connector.config
                for key in pluginConnector.configHints.map(\.key) + packageEnvironmentKeys where inputs.configInputs[own(key)] == nil {
                    if let value = connectorValue(for: key, in: connectorConfig, serviceType: pluginConnector.serviceType) {
                        inputs.configInputs[own(key)] = value
                    }
                }

                for hint in pluginConnector.credentialHints where inputs.credentialInputs[own(hint.key)] == nil {
                    if let value = credentialValue(for: hint.key, in: connector, serviceType: pluginConnector.serviceType)
                        ?? connectorValue(for: hint.key, in: connectorConfig, serviceType: pluginConnector.serviceType) {
                        inputs.credentialInputs[own(hint.key)] = value
                    }
                }
            }

            // A workspace with the plugin's activation is copied from the
            // accounts it binds, never from a row it doesn't.
            for hint in pluginConnector.credentialHints where activation == nil && inputs.credentialInputs[own(hint.key)] == nil {
                if let value = legacyGlobalCredentialValue(
                    for: hint.key,
                    workspace: workspace,
                    pluginConnector: pluginConnector,
                    globalConnectors: globalConnectors
                ) {
                    inputs.credentialInputs[own(hint.key)] = value
                }
            }
        }

        return inputs
    }

    static func shouldMapBaseURL(
        _ baseURL: String,
        toEnvironmentKey key: String,
        connector: PluginConnector? = nil
    ) -> Bool {
        let trimmedBaseURL = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedBaseURL.isEmpty else { return false }
        let normalizedKey = normalizedToken(key)
        guard normalizedKey.contains("url") else { return false }
        guard let connector else { return true }

        let serviceType = normalizedToken(connector.serviceType)
        if !serviceType.isEmpty, normalizedKey.contains(serviceType) {
            return true
        }

        let name = normalizedToken(connector.name)
        return !name.isEmpty && normalizedKey.contains(name)
    }

    /// The account this package's own (enabled) activation uses for the
    /// component, its default (`accounts(forComponent:)` puts it first),
    /// and only that one: the setup is copied from one account whole, its
    /// credentials, settings and URL together, so a second account's URL
    /// can never land beside the default's secret, and a row it never bound
    /// must not fill in a URL, setting or credential its account lacks. A
    /// workspace without the activation (one from before plugins had them)
    /// falls back to its rows no plugin is bound to. An account another
    /// plugin uses is never a source: two plugins of one service must not
    /// swap URLs or credentials.
    private func matchingConnectors(
        for pluginConnector: PluginConnector,
        activation: PluginActivation?,
        in workspace: Workspace,
        globalConnectors: [Connector]
    ) -> [Connector] {
        // One that is switched off here is not what this workspace uses, so
        // its address and keys are not what another one is set up with.
        let switchedOff = ConnectionSwitch.offAccountIDs(in: workspace)
        let ownAccounts = activation?
            .accounts(forComponent: CapabilityResourceOrigin.componentID(for: pluginConnector))
            .filter { !$0.isDeleted && !switchedOff.contains($0.id) } ?? []
        if activation != nil { return Array(ownAccounts.prefix(1)) }
        let enabledGlobalConnectorIDs = Set(workspace.enabledGlobalConnectorIDs.map(Self.normalizedID))
        let enabledGlobalConnectors = globalConnectors.filter { connector in
            enabledGlobalConnectorIDs.contains(Self.normalizedID(connector.id.uuidString))
        }
        let boundElsewhere = Set(WorkspaceCapabilityActivation.activations(of: workspace)
            .flatMap(\.bindings)
            .filter { !$0.isDeleted }
            .compactMap { $0.account?.id })
        let unbound = (workspace.connectors + enabledGlobalConnectors).filter { !boundElsewhere.contains($0.id) }
        var seen = Set<UUID>()
        return (ownAccounts + unbound.filter { connector in
            CapabilityRuntimeResourceMatcher.connectorMatches(pluginConnector, connector: connector)
        }).filter { seen.insert($0.id).inserted }
    }

    private func credentialValue(for key: String, in connector: Connector, serviceType: String) -> String? {
        let keyCandidates = Self.copyKeyCandidates(
            requestedKey: key,
            sourceKeys: connector.credentialKeys,
            serviceType: serviceType
        )

        for entityID in Self.copySourceEntityIDs(for: connector) {
            for candidate in keyCandidates {
                if let value = nonEmpty(secretStore.load(key: candidate, entityID: entityID)) {
                    return value
                }
            }
        }

        for sourceKey in keyCandidates {
            guard let index = connector.credentialKeys.firstIndex(where: {
                Self.keysMatch($0, sourceKey, serviceType: serviceType)
            }), index < connector.credentialValues.count else {
                continue
            }
            if let value = nonEmpty(connector.credentialValues[index]) {
                return value
            }
        }

        return nil
    }

    /// Recovers a credential from a pre-package-era global connector.
    ///
    /// The alias table below deliberately widens `REDCAP_API_TOKEN` to a bare
    /// `API_TOKEN`/`TOKEN`, so an unconstrained loop adopts whatever the
    /// *first* enabled global connector happened to store under that name — a
    /// Jira token becoming a REDCap token, which is precisely the failure this
    /// work exists to prevent (invariant #1: a secret belongs to one
    /// connector). What may be read therefore depends on how much is known
    /// about the owner:
    ///
    /// - The ID resolves to a live row: the row's own service type must match,
    ///   and then the widened aliases are safe — the owner vouches for them.
    /// - The ID resolves to nothing (the row was deleted, its Keychain entries
    ///   outlived it): only a key that already names this service is
    ///   attributable, so aliases are dropped and an unqualified requested key
    ///   is skipped entirely.
    ///
    /// Takes the whole `PluginConnector` rather than just its service type so it
    /// can ask `connectorMatches` the same question `matchingConnectors` asked,
    /// instead of re-deriving the answer from a service-type comparison that
    /// would drift if the matcher changed.
    private func legacyGlobalCredentialValue(
        for key: String,
        workspace: Workspace,
        pluginConnector: PluginConnector,
        globalConnectors: [Connector]
    ) -> String? {
        let serviceType = pluginConnector.serviceType
        let aliasedCandidates = Self.copyKeyCandidates(
            requestedKey: key,
            sourceKeys: Self.legacyCredentialKeyAliases(for: key, serviceType: serviceType),
            serviceType: serviceType
        )
        let servicePrefix = Self.normalizedToken(serviceType)
        let isServiceQualifiedKey = !servicePrefix.isEmpty
            && Self.normalizedToken(key).contains(servicePrefix)
        // Same first-wins dedup `copyKeyCandidates` applies at :295. Without it
        // this triple is 3 probes for 2 distinct keys on every shipped hint,
        // because every credential hint in the catalog is already uppercase —
        // and this branch only runs when the preceding probe missed, so the
        // repeat is always paid in full.
        var seenUnattributed = Set<String>()
        let unattributedCandidates = isServiceQualifiedKey
            ? [key, key.uppercased(), key.lowercased()].filter { seenUnattributed.insert($0).inserted }
            : []
        let wantedServiceType = CapabilityRuntimeResourceMatcher.normalizedServiceType(serviceType)
        let connectorsByID = Dictionary(
            globalConnectors.map { (Self.normalizedID($0.id.uuidString), $0) },
            uniquingKeysWith: { first, _ in first }
        )

        for rawID in workspace.enabledGlobalConnectorIDs {
            guard let connectorID = UUID(uuidString: rawID) else { continue }
            let keyCandidates: [String]
            if let source = connectorsByID[Self.normalizedID(rawID)] {
                guard CapabilityRuntimeResourceMatcher.normalizedServiceType(source.serviceType)
                    == wantedServiceType else { continue }
                // If the matcher claims this row, `installationInputs` already
                // swept it through `credentialValue` — over a superset of these
                // key candidates and a superset of these entity IDs — and got
                // nil, which is the only reason control reached here. Repeating
                // it cannot find anything, and on this user's store that dead
                // branch was a third of every load the sweep issued. The rows
                // the matcher does *not* claim (an empty or "custom" package
                // service type, where `connectorMatches` bails before comparing)
                // are still worth reading: nothing else has looked at them.
                if CapabilityRuntimeResourceMatcher.connectorMatches(pluginConnector, connector: source) {
                    continue
                }
                keyCandidates = aliasedCandidates
            } else {
                keyCandidates = unattributedCandidates
            }
            guard !keyCandidates.isEmpty else { continue }

            for entityID in Self.copySourceEntityIDs(for: connectorID) {
                for candidate in keyCandidates {
                    if let value = nonEmpty(secretStore.load(key: candidate, entityID: entityID)) {
                        return value
                    }
                }
            }
        }
        return nil
    }

    private static func copySourceEntityIDs(for connectorID: UUID) -> [String] {
        [
            KeychainSecretStore.connectorEntityID(for: connectorID),
            "agentflow-\(connectorID.uuidString)"
        ]
    }

    private static func copySourceEntityIDs(for connector: Connector) -> [String] {
        var entityIDs = KeychainSecretStore.connectorEntityIDs(for: connector)
        let agentFlowEntityID = "agentflow-\(connector.id.uuidString)"
        if !entityIDs.contains(agentFlowEntityID) {
            entityIDs.append(agentFlowEntityID)
        }
        return entityIDs
    }

    private func connectorValue(
        for key: String,
        in values: [String: String],
        serviceType: String
    ) -> String? {
        for (sourceKey, value) in values where Self.keysMatch(sourceKey, key, serviceType: serviceType) {
            if let value = nonEmpty(value) {
                return value
            }
        }
        return nil
    }

    private func nonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    private static func copyKeyCandidates(
        requestedKey: String,
        sourceKeys: [String],
        serviceType: String
    ) -> [String] {
        var candidates: [String] = [requestedKey, requestedKey.uppercased(), requestedKey.lowercased()]
        candidates += legacyCredentialKeyAliases(for: requestedKey, serviceType: serviceType)
        candidates += sourceKeys.filter { keysMatch($0, requestedKey, serviceType: serviceType) }

        var seen = Set<String>()
        return candidates.filter { seen.insert($0).inserted }
    }

    private static func legacyCredentialKeyAliases(for key: String, serviceType: String) -> [String] {
        let normalizedKey = normalizedToken(key)
        let servicePrefix = normalizedToken(serviceType)
        var aliases: [String] = []

        if !servicePrefix.isEmpty, normalizedKey.hasPrefix(servicePrefix) {
            let suffix = String(normalizedKey.dropFirst(servicePrefix.count))
            if suffix == "email" {
                aliases += ["EMAIL", "USERNAME"]
            }
            if suffix == "apitoken" || suffix == "token" || suffix == "apikey" || suffix == "key" {
                aliases += ["API_TOKEN", "TOKEN", "\(serviceType.uppercased())_TOKEN"]
            }
        }

        return aliases
    }

    private static func keysMatch(_ sourceKey: String, _ requestedKey: String, serviceType: String) -> Bool {
        let source = normalizedToken(sourceKey)
        let requested = normalizedToken(requestedKey)
        guard !source.isEmpty, !requested.isEmpty else { return false }
        if source == requested { return true }

        let servicePrefix = normalizedToken(serviceType)
        guard !servicePrefix.isEmpty, requested.hasPrefix(servicePrefix) else {
            return false
        }

        let unprefixedRequested = String(requested.dropFirst(servicePrefix.count))
        return !unprefixedRequested.isEmpty && source == unprefixedRequested
    }

    private static func normalizedToken(_ value: String) -> String {
        String(value.lowercased().filter { $0.isLetter || $0.isNumber })
    }

    private static func normalizedID(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
    }
}

private extension OnboardingCapabilityInstallationInputs {
    var isEmpty: Bool {
        credentialInputs.isEmpty && configInputs.isEmpty && baseURLOverrides.isEmpty
    }
}
