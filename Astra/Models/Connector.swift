import Foundation
import SwiftData
import ASTRACore

@Model
public final class Connector {
    public var id: UUID
    /// Mutable only at a credential cutover; account and binding IDs stay stable.
    public var credentialNamespaceID: UUID?
    public var name: String
    public var serviceType: String  // "jira", "slack", "github", "database", "rest_api", "custom"
    public var icon: String
    public var connectorDescription: String

    // Connection
    public var baseURL: String
    public var authMethod: String  // "basic", "bearer", "api_key", "none"

    // Credentials (keys stored here, values in Keychain)
    public var credentialKeys: [String]
    // Legacy: kept for migration. New credentials go to Keychain only.
    public var credentialValues: [String]

    // Configuration (non-secret — visible in UI, e.g. projects, repos)
    public var configKeys: [String]
    public var configValues: [String]

    public var isGlobal: Bool = false
    public var testHTTPMethod: String = "GET"
    public var notes: String
    public var originPackageID: String?
    public var originPackageVersion: String?
    public var originComponentID: String?
    public var originComponentKind: String?
    public var originSourceKind: String?
    /// Original V20 account label retained for migration and authored accounts.
    public var accountAlias: String?
    public var createdAt: Date
    public var updatedAt: Date

    public var skill: Skill?
    public var workspace: Workspace?

    /// Plugin connector components this row serves as the account for.
    @Relationship(deleteRule: .cascade, inverse: \AccountBinding.account)
    public var accountBindings: [AccountBinding] = []

    public init(
        name: String = "",
        serviceType: String = "custom",
        icon: String = "network",
        connectorDescription: String = "",
        baseURL: String = "",
        authMethod: String = "none"
    ) {
        self.id = UUID()
        self.name = name
        self.serviceType = serviceType
        self.icon = icon
        self.connectorDescription = connectorDescription
        self.baseURL = baseURL
        self.authMethod = authMethod
        self.credentialKeys = []
        self.credentialValues = []
        self.configKeys = []
        self.configValues = []
        self.notes = ""
        self.originPackageID = nil
        self.originPackageVersion = nil
        self.originComponentID = nil
        self.originComponentKind = nil
        self.originSourceKind = nil
        self.createdAt = Date()
        self.updatedAt = Date()
    }

    // MARK: - Computed

    private var secretFacts: ConnectorSecretFacts {
        ConnectorSecretFacts(
            id: id,
            name: name,
            serviceType: serviceType,
            baseURL: baseURL,
            originPackageID: originPackageID,
            originComponentID: originComponentID,
            credentialNamespaceID: credentialNamespaceID
        )
    }

    /// Load credentials from Keychain. Legacy plaintext values are migrated at app launch.
    public var credentials: [String: String] {
        credentials(store: SecretStoreSeam.required)
    }

    public func credentials(store: SecretStore) -> [String: String] {
        ConnectorSecretSeam.required.loadAllCredentials(keys: credentialKeys, facts: secretFacts, store: store)
    }

    public func missingCredentialKeys(store: SecretStore = SecretStoreSeam.required) -> [String] {
        let resolved = credentials(store: store)
        return credentialKeys.filter { key in
            let value = resolved[key]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return value.isEmpty
        }
    }

    public var config: [String: String] {
        Dictionary(zip(configKeys, configValues), uniquingKeysWith: { _, last in last })
    }

    /// All key-value pairs merged (for passing as env vars to the process)
    public var allEnvironmentVariables: [String: String] {
        var merged = credentials
        for (k, v) in config { merged[k] = v }
        return merged
    }

    /// Save a credential value to Keychain and keep the key in SwiftData only
    /// after the secure write succeeds.
    ///
    /// `true` means "stored"; it does not distinguish a Keychain refusal from
    /// a value this connector is not allowed to hold. Callers that show the
    /// user why should use `saveCredentialChecked` instead.
    @discardableResult
    public func saveCredential(key: String, value: String, allowUserInteraction: Bool = false) -> Bool {
        saveCredentialChecked(
            key: key,
            value: value,
            allowUserInteraction: allowUserInteraction
        ).isSaved
    }

    /// The admission-controlled write. Every production credential write
    /// funnels through here so no entry point can bypass the checks — see
    /// `ConnectorCredentialAdmission` for why (a live Atlassian token was
    /// stored as a REDCap token and duly sent to REDCap).
    ///
    /// `declaredFormat` lets an installer pass the shape its capability
    /// package declared (`PluginConnector.CredentialHint.format`); when it is
    /// nil the built-in `ConnectorCredentialFormatRegistry` applies.
    @discardableResult
    public func saveCredentialChecked(
        key: String,
        value: String,
        allowUserInteraction: Bool = false,
        declaredFormat: ConnectorCredentialFormat? = nil
    ) -> ConnectorCredentialSaveOutcome {
        let upperKey = ConnectorCredentialKey.canonical(key)
        let decision = admissionDecision(key: upperKey, value: value, declaredFormat: declaredFormat, store: nil)
        guard decision.isAdmitted else {
            recordCredentialRejection(key: upperKey, verdict: decision.verdict)
            return .rejected(decision.verdict)
        }
        let outcome = ConnectorSecretSeam.required.saveCredentialReportingFailure(
            decision.normalizedValue,
            key: upperKey,
            facts: secretFacts,
            allowUserInteraction: allowUserInteraction
        )
        recordCredentialSaveResult(key: upperKey, saved: outcome.didWrite)
        return outcome.didWrite ? .saved : .keychainWriteFailed(diagnosis: outcome.diagnosis)
    }

    /// Puts back a value this connector was already holding, without asking
    /// admission whether it may.
    ///
    /// The one write that is allowed past the funnel above, and only because
    /// admission is the wrong question here. A compensating rollback is not
    /// storing a new credential; it is undoing an overwrite it should never
    /// have performed, and the value it puts back was admitted when it was
    /// first stored. Re-judging it means a package that has since tightened a
    /// format — or a reuse scan that now sees the value on a sibling connector
    /// — can refuse the restore, and the refusal does not protect anything: the
    /// prior value is already gone from the Keychain, so all "no" achieves is
    /// leaving the connector holding the failed install's value instead.
    ///
    /// Returns whether the Keychain write landed. Callers must not discard it:
    /// a failed restore means a credential the user had working is now gone,
    /// which is worse than the failure that triggered the rollback and is the
    /// one thing they cannot discover for themselves.
    public func restorePreviouslyStoredCredential(
        key: String,
        value: String,
        allowUserInteraction: Bool = false
    ) -> Bool {
        let upperKey = ConnectorCredentialKey.canonical(key)
        let saved = ConnectorSecretSeam.required.saveCredential(
            value,
            key: upperKey,
            facts: secretFacts,
            allowUserInteraction: allowUserInteraction
        )
        recordCredentialSaveResult(key: upperKey, saved: saved)
        return saved
    }

    /// Store-injectable twin of `restorePreviouslyStoredCredential(key:value:allowUserInteraction:)`.
    @discardableResult
    func restorePreviouslyStoredCredential(key: String, value: String, store: SecretStore) -> Bool {
        let upperKey = ConnectorCredentialKey.canonical(key)
        let saved = ConnectorSecretSeam.required.saveCredential(
            value, key: upperKey, facts: secretFacts, store: store)
        recordCredentialSaveResult(key: upperKey, saved: saved)
        return saved
    }

    /// Test seam for credential key normalization and persistence behavior.
    /// Production uses `saveCredential(key:value:)` so KeychainService remains
    /// the single app-facing persistence boundary. Routes through
    /// `ConnectorSecretSeam` (not `KeychainSecretStore` directly) since
    /// `ASTRAModels` cannot depend on `ASTRAPersistence`.
    @discardableResult
    func saveCredential(key: String, value: String, store: SecretStore) -> Bool {
        saveCredentialChecked(key: key, value: value, store: store).isSaved
    }

    /// Store-injectable twin of `saveCredentialChecked(key:value:allowUserInteraction:declaredFormat:)`.
    /// Runs the identical admission pass so tests cannot diverge from
    /// production on what is storable.
    @discardableResult
    func saveCredentialChecked(
        key: String,
        value: String,
        store: SecretStore,
        declaredFormat: ConnectorCredentialFormat? = nil
    ) -> ConnectorCredentialSaveOutcome {
        let upperKey = ConnectorCredentialKey.canonical(key)
        let decision = admissionDecision(key: upperKey, value: value, declaredFormat: declaredFormat, store: store)
        guard decision.isAdmitted else {
            recordCredentialRejection(key: upperKey, verdict: decision.verdict)
            return .rejected(decision.verdict)
        }
        let ok = ConnectorSecretSeam.required.saveCredential(
            decision.normalizedValue, key: upperKey, facts: secretFacts, store: store)
        if !ok {
            AuditLoggingSeam.required.audit(.keychainSaveFailed, category: "Keychain", fields: [
                "scope": "connector"
            ], level: .warning)
        }
        recordCredentialSaveResult(key: upperKey, saved: ok)
        // No diagnosis: this twin writes through an injected `SecretStore`, so
        // there is no Keychain layer under it to have an opinion.
        return ok ? .saved : .keychainWriteFailed(diagnosis: nil)
    }

    /// The cross-service reuse rule is the only one that needs the rest of
    /// the store, and it degrades to "not performed" rather than blocking
    /// when this connector has not been inserted yet (the install and
    /// chat-driven creation paths both save before the row exists). The other
    /// three rules are pure and always run.
    private func admissionDecision(
        key: String,
        value: String,
        declaredFormat: ConnectorCredentialFormat?,
        store: SecretStore?
    ) -> ConnectorCredentialAdmissionDecision {
        var scan = ConnectorCredentialReuseScan.notPerformed
        if let context = modelContext {
            scan = store.map {
                ConnectorSecurityPolicy.credentialReuseScan(for: value, excluding: self, in: context, store: $0)
            } ?? ConnectorSecurityPolicy.credentialReuseScan(for: value, excluding: self, in: context)
        }
        if scan.wasTruncated {
            AuditLoggingSeam.required.audit(.connectorSecretAdded, category: "Keychain", fields: [
                "connector_id": id.uuidString,
                "service_type": serviceType,
                "result": "reuse_scan_truncated",
                "scanned_connector_count": String(scan.scannedConnectorCount)
            ], level: .warning)
        }
        return ConnectorCredentialAdmission.evaluate(
            key: key,
            value: value,
            serviceType: serviceType,
            declaredFormat: declaredFormat ?? packageDeclaredFormat(key: key),
            reuseSites: scan.sites
        )
    }

    /// The format the capability package that installed this connector
    /// declares for `key`.
    ///
    /// Only the installer passes `declaredFormat` explicitly, so without this
    /// every *later* write — rotating a token in Configure › Connectors, a
    /// repair, a copied setup — evaluated a third-party credential against no
    /// format at all and stored a value the package had said was invalid. The
    /// package is the authority and stays the authority; the row only carries
    /// the origin needed to ask it again.
    private func packageDeclaredFormat(key: String) -> ConnectorCredentialFormat? {
        ConnectorDeclaredCredentialFormatSeam.declaredFormat(
            originPackageID: originPackageID,
            originComponentID: originComponentID,
            key: key
        )
    }

    /// Rejections are audited with the reason but never the value, and never
    /// the offending connector's name beyond what the audit stream already
    /// records for this connector.
    private func recordCredentialRejection(key: String, verdict: ConnectorCredentialAdmissionVerdict) {
        AuditLoggingSeam.required.audit(.connectorSecretRejected, category: "Keychain", fields: [
            "connector_id": id.uuidString,
            "service_type": serviceType,
            "credential_key": key,
            "reason": verdict.auditReason
        ], level: .warning)
    }

    /// Records the key only after the Keychain write succeeds — audit logging lives in `ConnectorSecretPersistence`.
    private func recordCredentialSaveResult(key upperKey: String, saved: Bool) {
        // Find existing entry case-insensitively to avoid duplicates
        if let idx = credentialKeys.firstIndex(where: { ConnectorCredentialKey.same($0, upperKey) }) {
            if saved {
                // Normalize key to uppercase and clear legacy value
                credentialKeys[idx] = upperKey
                if idx < credentialValues.count {
                    credentialValues[idx] = ""
                }
            }
        } else if saved {
            credentialKeys.append(upperKey)
            credentialValues.append("")
        }
        if saved {
            updatedAt = Date()
        }
    }

    /// Remove a credential from both Keychain and SwiftData.
    public func removeCredential(at index: Int) {
        guard index < credentialKeys.count else { return }
        let key = credentialKeys[index]
        ConnectorSecretSeam.required.deleteCredential(key: key, facts: secretFacts)
        credentialKeys.remove(at: index)
        if index < credentialValues.count {
            credentialValues.remove(at: index)
        }
        updatedAt = Date()
    }

    /// Remove a single credential from Keychain (and SwiftData) by key
    /// rather than index — used to compensate a partially-saved multi-
    /// credential batch (e.g. one hint saved, a later one failed) without
    /// needing the key's current position in `credentialKeys`.
    public func removeCredential(forKey key: String) {
        let upperKey = ConnectorCredentialKey.canonical(key)
        if let index = credentialKeys.firstIndex(where: { $0.caseInsensitiveCompare(upperKey) == .orderedSame }) {
            removeCredential(at: index)
        } else {
            ConnectorSecretSeam.required.deleteCredential(key: upperKey, facts: secretFacts)
        }
    }

    /// Look up a single credential's current Keychain value directly by
    /// key, normalizing case the same way `saveCredential`/
    /// `removeCredential(forKey:)` do — bypassing `credentialKeys`
    /// entirely. Callers that reset `credentialKeys` to a package's
    /// declared hint spelling (not necessarily uppercase) right before
    /// checking "does this key already have a value" cannot trust that
    /// array's current casing to find an already-uppercased Keychain entry.
    public func currentCredentialValue(forKey key: String) -> String? {
        let value = ConnectorSecretSeam.required.loadCredential(key: ConnectorCredentialKey.canonical(key), facts: secretFacts)
        return (value?.isEmpty == false) ? value : nil
    }

    /// Moves each of `keys` that holds a plain value on this row into the
    /// Keychain, one at a time: a setting leaves `configKeys` (and becomes a
    /// credential key) only once its value reads back from the Keychain, so
    /// a failed write keeps it here for the next try. A different value the
    /// Keychain already holds for the key is left for the person to settle.
    /// Each Keychain write is handed to `record` as it lands, for a caller
    /// whose later step can fail to `undo`.
    @discardableResult
    public func moveSettingsToKeychain(
        _ keys: Set<String>,
        store: SecretStore = SecretStoreSeam.required,
        recording record: (ConnectorSettingSecretWrite) -> Void = { _ in }
    ) -> [String] {
        let secrets = ConnectorSecretSeam.required
        var moved: [String] = []
        for key in configKeys where keys.contains(key) {
            let value = configValue(key)
            guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            let upperKey = ConnectorCredentialKey.canonical(key)
            let facts = secretFacts
            func held() -> String? { secrets.loadAllCredentials(keys: [upperKey], facts: facts, store: store)[upperKey] }
            let existing = held()
            if let existing, !existing.isEmpty, existing != value { continue }
            if existing != value {
                guard secrets.saveCredential(value, key: upperKey, facts: facts, store: store) else { continue }
                record(ConnectorSettingSecretWrite(key: upperKey, facts: facts, previousValue: existing))
                guard held() == value else { continue }
            }
            if let index = configKeys.firstIndex(of: key) {
                configKeys.remove(at: index)
                if index < configValues.count { configValues.remove(at: index) }
            }
            if !credentialKeys.contains(where: { $0.caseInsensitiveCompare(key) == .orderedSame }) {
                while credentialValues.count < credentialKeys.count { credentialValues.append("") }
                credentialKeys.append(key)
                credentialValues.append("")
            }
            moved.append(key)
        }
        if !moved.isEmpty {
            updatedAt = Date()
            AuditLoggingSeam.required.audit(.keychainSecretsMigrated, category: "Keychain", fields: [
                "scope": "connector_setting", "result": "moved", "key_count": String(moved.count)
            ], level: .info)
        }
        return moved
    }

    /// Delete all Keychain entries when connector is deleted.
    public func cleanupKeychain() {
        keychainCleanup.run()
    }

    /// `cleanupKeychain()` as a value, so a deletion can record it durably
    /// and run it once the connector's row is gone.
    public var keychainCleanup: ConnectorKeychainCleanup {
        ConnectorKeychainCleanup(
            connectorID: id, name: name, serviceType: serviceType, baseURL: baseURL,
            originPackageID: originPackageID, originComponentID: originComponentID,
            isStanfordOutlookMail: isStanfordOutlookMail,
            credentialNamespaceID: credentialNamespaceID,
            outlookCredentialFormat: OutlookCredentialIdentity.format(keys: configKeys, values: configValues)
        )
    }

    // MARK: - Stanford Outlook Mail (pure members)
    //
    // Moved from `Astra/Services/Capabilities/StanfordOutlookMail.swift` as
    // part of Track A2.5 — `testConnection()` below needs `isStanfordOutlookMail`
    // and `outlookEmail`, and both only touch this class's own stored
    // properties, so they belong here rather than behind a seam. The
    // "stanford_outlook_mail" service-type ID and "ASTRA_MAIL_EMAIL" config
    // key are duplicated (not imported) from `StanfordOutlookMail.serviceType`/
    // `.emailKey` in the app-target file, which remains the source of truth
    // for the rest of the Outlook OAuth/Graph flow — these are fixed
    // connector-type identifiers, not values expected to change independently
    // on either side.
    public var isStanfordOutlookMail: Bool {
        serviceType == "stanford_outlook_mail"
    }

    public func configValue(_ key: String) -> String {
        guard let index = configKeys.firstIndex(of: key), index < configValues.count else {
            return ""
        }
        return configValues[index]
    }

    public func setConfigValue(_ key: String, value: String) {
        let normalizedKey = key.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard !normalizedKey.isEmpty else { return }
        if let index = configKeys.firstIndex(of: normalizedKey) {
            if index < configValues.count {
                configValues[index] = value
            }
        } else {
            configKeys.append(normalizedKey)
            configValues.append(value)
        }
        updatedAt = Date()
    }

    public var outlookEmail: String {
        configValue("ASTRA_MAIL_EMAIL")
    }

    // MARK: - Connectivity Test

    /// Test the connection by hitting a known health endpoint.
    /// Returns (success, message) tuple.
    public func testConnection(
        store: SecretStore = SecretStoreSeam.required,
        transport: any ConnectorHTTPTransport = URLSessionConnectorHTTPTransport(),
        source: String = "manual",
        workspaceID: UUID? = nil,
        packageID: String? = nil,
        traceID: String? = nil
    ) async -> (Bool, String) {
        let auditContext = connectorTestAuditFields(
            source: source,
            workspaceID: workspaceID,
            packageID: packageID,
            traceID: traceID
        )
        AuditLoggingSeam.required.audit(.connectorTested, category: "Keychain", fields: auditContext.merging([
            "result": "started"
        ], uniquingKeysWith: { _, new in new }))

        if isStanfordOutlookMail {
            do {
                let facts = ConnectorOutlookFacts(id: id, name: name, serviceType: serviceType, configKeys: configKeys, configValues: configValues,
                    credentialNamespaceID: credentialNamespaceID, outlookCredentialFormat: outlookCredentialFormat)
                let result = try await OutlookMailConnectionSeam.required.testConnection(facts: facts)
                guard !isDeleted, facts == ConnectorOutlookFacts(id: id, name: name, serviceType: serviceType,
                    configKeys: configKeys, configValues: configValues, credentialNamespaceID: credentialNamespaceID,
                    outlookCredentialFormat: outlookCredentialFormat) else {
                    return (false, "This account changed while testing. Retry the connection check.")
                }
                // Applied per changed key (not a wholesale configKeys/
                // configValues replacement) so a live config edit made to
                // self while the network call above was in flight isn't
                // silently rolled back to the pre-await snapshot.
                for (key, value) in result.changedConfigEntries {
                    setConfigValue(key, value: value)
                }
                updatedAt = Date()
                AuditLoggingSeam.required.audit(.connectorTested, category: "Keychain", fields: auditContext.merging([
                    "credential_evidence": "microsoft_graph_oauth",
                    "credential_state": "authenticated",
                    "auth_verified": "true",
                    "connector_updated_at": Self.auditTimestamp(updatedAt),
                    "result": "success"
                ], uniquingKeysWith: { _, new in new }))
                let identity = result.mail ?? result.userPrincipalName ?? outlookEmail
                return (true, identity.isEmpty ? "Connected to Microsoft Graph" : "Connected as \(identity)")
            } catch {
                AuditLoggingSeam.required.audit(.connectorTested, category: "Keychain", fields: auditContext.merging([
                    "credential_evidence": "microsoft_graph_oauth",
                    "credential_state": "failed",
                    "auth_verified": "false",
                    "connector_updated_at": Self.auditTimestamp(updatedAt),
                    "result": "oauth_failed",
                    "error_type": String(describing: type(of: error))
                ], uniquingKeysWith: { _, new in new }), level: .warning)
                return (false, error.localizedDescription)
            }
        }

        guard !baseURL.isEmpty, let base = URL(string: baseURL) else {
            AuditLoggingSeam.required.audit(.connectorTested, category: "Keychain", fields: auditContext.merging([
                "credential_evidence": "connector_auth_v1",
                "credential_state": "unknown",
                "auth_verified": "false",
                "credential_key_count": String(credentialKeys.count),
                "connector_updated_at": Self.auditTimestamp(updatedAt),
                "result": "missing_base_url"
            ], uniquingKeysWith: { _, new in new }), level: .warning)
            return (false, "No base URL configured")
        }

        if let violation = ConnectorSecurityPolicy.credentialTransportViolation(
            baseURL: baseURL,
            authMethod: authMethod,
            credentialKeys: credentialKeys
        ) {
            AuditLoggingSeam.required.audit(.connectorTested, category: "Keychain", fields: auditContext.merging([
                "credential_evidence": "connector_auth_v1",
                "credential_state": "unknown",
                "auth_verified": "false",
                "credential_key_count": String(credentialKeys.count),
                "connector_updated_at": Self.auditTimestamp(updatedAt),
                "result": "unsafe_base_url"
            ], uniquingKeysWith: { _, new in new }), level: .warning)
            return (false, violation)
        }

        let creds = credentials(store: store)
        let missingKeys = missingCredentialKeys(store: store)
        if authMethod != "none", !credentialKeys.isEmpty, !missingKeys.isEmpty {
            AuditLoggingSeam.required.audit(.connectorTested, category: "Keychain", fields: auditContext.merging([
                "credential_evidence": "connector_auth_v1",
                "credential_state": "missing",
                "auth_verified": "false",
                "credential_key_count": String(credentialKeys.count),
                "connector_updated_at": Self.auditTimestamp(updatedAt),
                "result": "missing_credentials",
                "missing_count": String(missingKeys.count)
            ], uniquingKeysWith: { _, new in new }), level: .warning)
            return (false, "Missing Keychain value: \(missingKeys.joined(separator: ", "))")
        }

        let normalizedServiceType = serviceType.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let method: String
        if normalizedServiceType == "redcap", testHTTPMethod.isEmpty || testHTTPMethod.uppercased() == "GET" {
            method = "POST"
        } else {
            method = testHTTPMethod.isEmpty ? "GET" : testHTTPMethod.uppercased()
        }

        if normalizedServiceType == "jira" {
            let outcome = await JiraConnectorAuthTester(
                connectorID: id,
                baseURL: base,
                authMethod: authMethod,
                credentials: creds,
                config: config,
                transport: transport
            ).test()
            AuditLoggingSeam.required.audit(
                .connectorTested,
                category: "Keychain",
                fields: outcome.auditFields(adding: auditContext.merging([
                    "credential_key_count": String(credentialKeys.count),
                    "connector_updated_at": Self.auditTimestamp(updatedAt)
                ], uniquingKeysWith: { _, new in new })),
                level: outcome.level
            )
            return (outcome.success, outcome.message)
        }

        let testPath: String
        switch normalizedServiceType {
        case "github": testPath = "/user"
        case "slack": testPath = "/auth.test"
        case "confluence": testPath = "/rest/api/content?limit=1"
        default: testPath = ""
        }

        let testURL = testPath.isEmpty ? base : ConnectorRequestBuilder.url(base: base, path: testPath)
        var request = URLRequest(url: testURL)
        request.httpMethod = method
        request.timeoutInterval = 10

        // For POST with api_key auth, send token as form body (e.g. REDCap).
        // REDCap uses the version endpoint for setup validation because it
        // exercises token auth without reading project metadata or records.
        if method == "POST" && authMethod == "api_key" {
            let token = creds.first { $0.key.contains("TOKEN") || $0.key.contains("KEY") }?.value
                ?? creds.first?.value ?? ""
            let encodedToken = token.addingPercentEncoding(withAllowedCharacters: .urlQueryValueAllowed) ?? token
            request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            request.httpBody = "token=\(encodedToken)&content=version&format=json&returnFormat=json".data(using: .utf8)
        } else {
            ConnectorRequestBuilder.applyAuthentication(authMethod: authMethod, credentials: creds, to: &request)
            request.setValue("application/json", forHTTPHeaderField: "Accept")
        }

        if normalizedServiceType == "redcap" {
            return await executeREDCapTestRequest(request, transport: transport, auditContext: auditContext)
        }
        return await executeTestRequest(request, transport: transport, auditContext: auditContext)
    }

    private func executeREDCapTestRequest(
        _ request: URLRequest,
        transport: any ConnectorHTTPTransport,
        auditContext: [String: String]
    ) async -> (Bool, String) {
        do {
            let (data, response) = try await transport.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                AuditLoggingSeam.required.audit(.connectorTested, category: "Keychain", fields: auditContext.merging([
                    "credential_evidence": "connector_auth_v1",
                    "credential_state": "unknown",
                    "auth_verified": "false",
                    "credential_key_count": String(credentialKeys.count),
                    "connector_updated_at": Self.auditTimestamp(updatedAt),
                    "result": "unknown_response"
                ], uniquingKeysWith: { _, new in new }), level: .warning)
                return (false, "Unknown response from REDCap")
            }

            if (200...299).contains(http.statusCode) {
                if let apiError = redcapAPIError(in: data) {
                    AuditLoggingSeam.required.audit(.connectorTested, category: "Keychain", fields: auditContext.merging([
                        "credential_evidence": "connector_auth_v1",
                        "credential_state": "rejected",
                        "auth_verified": "false",
                        "credential_key_count": String(credentialKeys.count),
                        "connector_updated_at": Self.auditTimestamp(updatedAt),
                        "result": "api_error",
                        "http_status": String(http.statusCode)
                    ], uniquingKeysWith: { _, new in new }), level: .warning)
                    return (false, apiError)
                }

                AuditLoggingSeam.required.audit(.connectorTested, category: "Keychain", fields: auditContext.merging([
                    "credential_evidence": "connector_auth_v1",
                    "credential_state": "authenticated",
                    "auth_verified": "true",
                    "credential_key_count": String(credentialKeys.count),
                    "connector_updated_at": Self.auditTimestamp(updatedAt),
                    "result": "success",
                    "http_status": String(http.statusCode),
                    "endpoint_kind": "redcap.version"
                ], uniquingKeysWith: { _, new in new }))
                return (true, "REDCap version endpoint responded successfully")
            }

            AuditLoggingSeam.required.audit(.connectorTested, category: "Keychain", fields: auditContext.merging([
                "credential_evidence": "connector_auth_v1",
                "credential_state": http.statusCode == 401 || http.statusCode == 403 ? "rejected" : "unknown",
                "auth_verified": "false",
                "credential_key_count": String(credentialKeys.count),
                "connector_updated_at": Self.auditTimestamp(updatedAt),
                "result": http.statusCode == 401 || http.statusCode == 403 ? "auth_failed" : "http_error",
                "http_status": String(http.statusCode),
                "endpoint_kind": "redcap.version"
            ], uniquingKeysWith: { _, new in new }), level: .warning)
            return (false, "REDCap returned HTTP \(http.statusCode)")
        } catch {
            AuditLoggingSeam.required.audit(.connectorTested, category: "Keychain", fields: auditContext.merging([
                "credential_evidence": "connector_auth_v1",
                "credential_state": "unknown",
                "auth_verified": "false",
                "credential_key_count": String(credentialKeys.count),
                "connector_updated_at": Self.auditTimestamp(updatedAt),
                "result": "request_failed",
                "endpoint_kind": "redcap.version",
                "error_type": String(describing: type(of: error))
            ], uniquingKeysWith: { _, new in new }), level: .warning)
            return (false, error.localizedDescription)
        }
    }

    private func redcapAPIError(in data: Data) -> String? {
        guard !data.isEmpty else { return nil }
        if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let message = object["error"] as? String,
           !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return message
        }
        if let string = String(data: data, encoding: .utf8) {
            let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.localizedCaseInsensitiveContains("error") {
                let oneLine = trimmed.replacingOccurrences(of: "\n", with: " ")
                return oneLine.count > 180 ? String(oneLine.prefix(180)) : oneLine
            }
        }
        return nil
    }

    private func executeTestRequest(
        _ request: URLRequest,
        transport: any ConnectorHTTPTransport,
        auditContext: [String: String]
    ) async -> (Bool, String) {
        do {
            let (_, response) = try await transport.data(for: request)
            if let http = response as? HTTPURLResponse {
                if (200...299).contains(http.statusCode) {
                    AuditLoggingSeam.required.audit(.connectorTested, category: "Keychain", fields: auditContext.merging([
                        "credential_evidence": "connector_auth_v1",
                        "credential_state": "authenticated",
                        "auth_verified": "true",
                        "credential_key_count": String(credentialKeys.count),
                        "connector_updated_at": Self.auditTimestamp(updatedAt),
                        "result": "success",
                        "http_status": String(http.statusCode)
                    ], uniquingKeysWith: { _, new in new }))
                    return (true, "HTTP \(http.statusCode) — connected successfully")
                } else if http.statusCode == 401 || http.statusCode == 403 {
                    AuditLoggingSeam.required.audit(.connectorTested, category: "Keychain", fields: auditContext.merging([
                        "credential_evidence": "connector_auth_v1",
                        "credential_state": "rejected",
                        "auth_verified": "false",
                        "credential_key_count": String(credentialKeys.count),
                        "connector_updated_at": Self.auditTimestamp(updatedAt),
                        "result": "auth_failed",
                        "http_status": String(http.statusCode)
                    ], uniquingKeysWith: { _, new in new }), level: .warning)
                    return (false, "HTTP \(http.statusCode) — authentication failed")
                } else {
                    AuditLoggingSeam.required.audit(.connectorTested, category: "Keychain", fields: auditContext.merging([
                        "credential_evidence": "connector_auth_v1",
                        "credential_state": "unknown",
                        "auth_verified": "false",
                        "credential_key_count": String(credentialKeys.count),
                        "connector_updated_at": Self.auditTimestamp(updatedAt),
                        "result": "http_error",
                        "http_status": String(http.statusCode)
                    ], uniquingKeysWith: { _, new in new }), level: .warning)
                    return (false, "HTTP \(http.statusCode)")
                }
            }
            AuditLoggingSeam.required.audit(.connectorTested, category: "Keychain", fields: auditContext.merging([
                "credential_evidence": "connector_auth_v1",
                "credential_state": "unknown",
                "auth_verified": "false",
                "credential_key_count": String(credentialKeys.count),
                "connector_updated_at": Self.auditTimestamp(updatedAt),
                "result": "unknown_response"
            ], uniquingKeysWith: { _, new in new }), level: .warning)
            return (false, "Unknown response")
        } catch {
            AuditLoggingSeam.required.audit(.connectorTested, category: "Keychain", fields: auditContext.merging([
                "credential_evidence": "connector_auth_v1",
                "credential_state": "unknown",
                "auth_verified": "false",
                "credential_key_count": String(credentialKeys.count),
                "connector_updated_at": Self.auditTimestamp(updatedAt),
                "result": "request_failed",
                "error_type": String(describing: type(of: error))
            ], uniquingKeysWith: { _, new in new }), level: .warning)
            return (false, error.localizedDescription)
        }
    }

    private func connectorTestAuditFields(
        source: String,
        workspaceID: UUID?,
        packageID: String?,
        traceID: String?
    ) -> [String: String] {
        var fields = [
            "source": source,
            "connector_id": id.uuidString,
            "connector_name": name,
            "service_type": serviceType,
            "is_global": String(isGlobal),
            "auth_method": authMethod,
            "credential_key_count": String(credentialKeys.count),
            "config_key_count": String(configKeys.count)
        ]
        if let workspaceID = workspaceID ?? workspace?.id {
            fields["workspace_id"] = workspaceID.uuidString
        }
        if let packageID, !packageID.isEmpty {
            fields["package_id"] = packageID
        }
        if let traceID, !traceID.isEmpty {
            fields["trace_id"] = traceID
        }
        return fields
    }

    private static func auditTimestamp(_ date: Date) -> String {
        ISO8601DateFormatter().string(from: date)
    }

    /// Summary line for display
    public var displaySummary: String {
        var parts: [String] = []
        if !baseURL.isEmpty {
            if let host = URL(string: baseURL)?.host {
                parts.append(host)
            } else {
                parts.append(baseURL)
            }
        }
        if !configKeys.isEmpty {
            let configSummary = configKeys.prefix(2).joined(separator: ", ")
            parts.append(configSummary)
        }
        return parts.isEmpty ? serviceType : parts.joined(separator: " · ")
    }
}

extension CharacterSet {
    /// Characters safe for a URL-encoded form *value* (excludes &, =, +).
    public static let urlQueryValueAllowed: CharacterSet = {
        var cs = CharacterSet.urlQueryAllowed
        cs.remove(charactersIn: "&=+")
        return cs
    }()
}

/// Everything deleting a connector's Keychain items needs, with no secret in
/// it: the fields its stable credential namespace is derived from.
public struct ConnectorKeychainCleanup: Codable, Equatable, Sendable {
    public let connectorID: UUID
    public let name: String
    public let serviceType: String
    public let baseURL: String
    public let originPackageID: String?
    public let originComponentID: String?
    public let isStanfordOutlookMail: Bool
    public var credentialNamespaceID: UUID? = nil
    public var outlookCredentialFormat: String? = nil
    /// Old cleanup records own legacy OAuth. Generic-only staging explicitly
    /// opts out so rollback never clears a live legacy authorization.
    public var includesOutlookCredentials: Bool? = nil

    public var secretFacts: ConnectorSecretFacts {
        ConnectorSecretFacts(id: connectorID, name: name, serviceType: serviceType, baseURL: baseURL,
            originPackageID: originPackageID, originComponentID: originComponentID,
            credentialNamespaceID: credentialNamespaceID, outlookCredentialFormat: outlookCredentialFormat,
            includesOutlookCredentials: includesOutlookCredentials != false)
    }

    /// Why a cleanup runs: its connector was deleted, or a live connector's
    /// credentials moved to a new namespace and this is the one it left
    /// (`ConnectorCredentialGenerationJournal`). The log line names it, so
    /// retiring a live connector's old namespace isn't read as a deletion.
    public enum Cause: String, Sendable {
        case deletedConnector = "deleted_connector"
        case retiredGeneration = "retired_generation"
    }

    /// True when every credential namespace was cleared, so a caller with a
    /// durable record can keep it for a retry otherwise. Namespaces in
    /// `sparing` are still used by a live connector and are left alone, as
    /// is the Outlook registry entry when `keepRegistryEntry` is set. The
    /// log line says which it was: a cleanup that failed, as when the
    /// Keychain can't be opened, reports `result=failed`, not a deletion.
    @discardableResult
    public func run(sparing: Set<String> = [], keepRegistryEntry: Bool = false, cause: Cause = .deletedConnector) -> Bool {
        // The registry entry is cleanup too: a stale one is still handed to
        // approved runs, so a failure to remove it keeps the cleanup owed.
        var registryCleared = true
        if isStanfordOutlookMail, !keepRegistryEntry {
            registryCleared = OutlookMailConnectionSeam.required.removeFromRegistry(connectorID: connectorID)
        }
        let cleared = ConnectorSecretSeam.required.deleteAllCredentialsReportingResult(facts: secretFacts, sparing: sparing)
            && registryCleared
        AuditLoggingSeam.required.audit(.connectorDeleted, category: "Keychain", fields: [
            "connector_id": connectorID.uuidString,
            "service_type": serviceType,
            "cleanup": cause.rawValue,
            "result": cleared ? "removed" : "failed"
        ], level: cleared ? .info : .warning)
        return cleared
    }
}

/// A setting's value `Connector.moveSettingsToKeychain` wrote into the
/// Keychain, and what the Keychain held for its key before (nil: nothing),
/// for a caller whose later step fails (a save, a mirror rewrite) to put
/// back. A failed move left behind would make the next one find a value of
/// its own there and refuse.
public struct ConnectorSettingSecretWrite: Equatable, Sendable {
    public let key: String
    public let facts: ConnectorSecretFacts
    public let previousValue: String?

    /// Puts back what the write replaced in `store`, the one it was made
    /// to. False when the Keychain refused.
    @discardableResult
    public func undo(store: SecretStore = SecretStoreSeam.required) -> Bool {
        let secrets = ConnectorSecretSeam.required
        if let previousValue, !previousValue.isEmpty {
            return secrets.saveCredential(previousValue, key: key, facts: facts, store: store)
        }
        return secrets.deleteCredential(key: key, facts: facts, store: store)
    }
}
