import Foundation
import SwiftData
import ASTRACore

@Model
public final class Skill {
    public var id: UUID
    /// Nil for legacy/authored rows using their own ID. Projections derive
    /// this from PluginActivation; recovered authored rows retain the reference.
    public var credentialNamespaceID: UUID? = nil
    public var secretNamespaceID: UUID { credentialNamespaceID ?? id }
    public var name: String
    public var skillDescription: String
    public var icon: String
    public var allowedTools: [String]
    public var disallowedTools: [String]
    public var customTools: [String]
    public var behaviorInstructions: String
    public var environmentKeys: [String]
    // Non-secret values remain here. Secret values are migrated to Keychain and
    // their stored placeholders are kept blank for compatibility.
    public var environmentValues: [String]
    public var originPackageID: String?
    public var originPackageVersion: String?
    public var originComponentID: String?
    public var originComponentKind: String?
    public var originSourceKind: String?
    public var createdAt: Date
    public var updatedAt: Date

    public var isGlobal: Bool = false
    public var isBuiltIn: Bool = false

    public static let builtInNames: Set<String> = [
        "Read-Only",
        "Safe Bash",
        "Test Runner",
        "Read-Only Explorer",
        "Safe Executor"
    ]

    /// What a workspace import appends to the name of a skill it recreates
    /// from a task's saved snapshot.
    public static let restoredNameSuffix = " (Restored)"

    public var isSystemBuiltIn: Bool {
        isBuiltIn || Self.isBuiltInName(name)
    }

    /// Left out of the lists a person browses capabilities in: a universal
    /// skill, or a workspace's own row an import restored under a universal
    /// skill's name, while that row carries nothing to manage (no account,
    /// local or custom tool, or setting of its own).
    ///
    /// Visibility only. The row stays the workspace's: whatever a task,
    /// routine or template already names keeps resolving, and the Skills tab
    /// keeps listing it, where it can be edited or deleted.
    public var isHiddenFromCapabilityLists: Bool {
        isSystemBuiltIn || isBareRestoredBuiltIn
    }

    /// The restored half of that rule alone: the workspace's own row, named
    /// after a universal skill by an import, with nothing of its own to
    /// manage. A universal skill under another name: like those, it is not
    /// offered for a new selection or attached to a new task
    /// (`WorkspaceCapabilities.composerSkills`, `offeredForSelection`).
    public var isBareRestoredBuiltIn: Bool {
        !isGlobal && Self.isRestoredBuiltInName(name)
            && connectors.isEmpty && localTools.isEmpty && customTools.isEmpty && environmentKeys.isEmpty
    }

    public static func isBuiltInName(_ name: String) -> Bool {
        builtInNames.contains(name.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// The name an import gives a row it recreates from a task's snapshot of
    /// a universal skill: "<built-in name> (Restored)". By name only; the row
    /// keeps its snapshot's own tools and instructions. Neither a built-in
    /// name nor a system built-in: it resolves, runs and can be deleted like
    /// any other of the workspace's skills.
    public static func isRestoredBuiltInName(_ name: String) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasSuffix(restoredNameSuffix) else { return false }
        return isBuiltInName(String(trimmed.dropLast(restoredNameSuffix.count)))
    }

    public var workspace: Workspace?

    @Relationship(inverse: \AgentTask.skills)
    public var tasks: [AgentTask] = []

    // Three-layer architecture: skills reference connectors and local tools
    @Relationship(inverse: \Connector.skill)
    public var connectors: [Connector] = []

    @Relationship(inverse: \LocalTool.skill)
    public var localTools: [LocalTool] = []

    /// What goes in the Keychain. Deliberately wider than what a run
    /// redacts — see `RunSecretRedaction.nonCredentialKeyNames` for the only
    /// names the two are allowed to disagree on.
    public static let secretPatterns = RunSecretRedaction.keychainBackedKeyPatterns

    public init(
        name: String = "",
        icon: String = "puzzlepiece.extension",
        skillDescription: String = "",
        allowedTools: [String] = [],
        disallowedTools: [String] = [],
        customTools: [String] = [],
        behaviorInstructions: String = "",
        environmentVariables: [String: String] = [:]
    ) {
        self.id = UUID()
        self.name = name
        self.icon = icon
        self.skillDescription = skillDescription
        self.allowedTools = allowedTools
        self.disallowedTools = disallowedTools
        self.customTools = customTools
        self.behaviorInstructions = behaviorInstructions
        self.environmentKeys = Array(environmentVariables.keys)
        self.environmentValues = Array(environmentVariables.values)
        self.originPackageID = nil
        self.originPackageVersion = nil
        self.originComponentID = nil
        self.originComponentKind = nil
        self.originSourceKind = nil
        self.createdAt = Date()
        self.updatedAt = Date()
        self.migrateSecretsToKeychain()
    }

    /// Environment variables as a dictionary (stored as parallel arrays for SwiftData compatibility)
    public var environmentVariables: [String: String] {
        get {
            var merged: [String: String] = [:]
            for (index, key) in environmentKeys.enumerated() {
                guard index < environmentValues.count else { continue }
                let value = valueForEnvironmentKey(at: index)
                if Self.isSecretEnvironmentKey(key) {
                    if !value.isEmpty {
                        merged[key] = value
                    }
                } else {
                    merged[key] = value
                }
            }
            return merged
        }
        set {
            let oldSecretKeys = environmentKeys.enumerated()
                .filter { Self.isSecretEnvironmentKey($0.element) }
                .map { $0.element }

            environmentKeys = []
            environmentValues = []

            for (key, value) in newValue {
                upsertEnvironmentEntry(key: key, value: value)
            }

            let newSecretKeys = Set(environmentKeys.filter(Self.isSecretEnvironmentKey))
            for key in oldSecretKeys where !newSecretKeys.contains(key) {
                let deleted = SkillSecretSeam.required.deleteSecret(key: key, skillID: secretNamespaceID)
                AuditLoggingSeam.required.audit(.skillSecretRemoved, category: "Keychain", fields: [
                    "skill_id": id.uuidString,
                    "result": deleted ? "removed" : "failed"
                ], level: deleted ? .info : .warning)
            }
        }
    }

    public static func isSecretEnvironmentKey(_ key: String) -> Bool {
        let upper = key.uppercased()
        return secretPatterns.contains { upper.contains($0) }
    }

    public var exportableEnvironmentValues: [String] {
        normalizedEnvironmentValues().enumerated().map { index, value in
            let key = environmentKeys[index]
            return Self.isSecretEnvironmentKey(key) ? "" : value
        }
    }

    public func valueForEnvironmentKey(at index: Int) -> String {
        valueForEnvironmentKey(at: index, store: SecretStoreSeam.required)
    }

    public func valueForEnvironmentKey(at index: Int, store: SecretStore) -> String {
        guard index < environmentKeys.count else { return "" }
        let key = environmentKeys[index]
        let storedValue = normalizedEnvironmentValue(at: index)
        guard Self.isSecretEnvironmentKey(key) else { return storedValue }
        return SkillSecretSeam.required.loadSecretValue(key: key, skillID: secretNamespaceID, store: store) ?? storedValue
    }

    @discardableResult
    public func upsertEnvironmentEntry(
        key rawKey: String,
        value: String,
        allowUserInteraction: Bool = false
    ) -> Bool {
        let key = rawKey.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard !key.isEmpty else { return false }

        if let index = environmentKeys.firstIndex(where: { $0.caseInsensitiveCompare(key) == .orderedSame }) {
            environmentKeys[index] = key
            return setEnvironmentValue(value, at: index, allowUserInteraction: allowUserInteraction)
        } else {
            environmentKeys.append(key)
            environmentValues.append("")
            return setEnvironmentValue(value, at: environmentKeys.count - 1, allowUserInteraction: allowUserInteraction)
        }
    }

    /// Returns whether the value was fully persisted — always `true` for
    /// non-secret keys, and `true` for secret keys only once the Keychain
    /// write actually succeeds.
    @discardableResult
    public func setEnvironmentValue(_ value: String, at index: Int, allowUserInteraction: Bool = false) -> Bool {
        guard index < environmentKeys.count else { return false }
        ensureEnvironmentValueCapacity()

        let key = environmentKeys[index]
        var succeeded = true
        if Self.isSecretEnvironmentKey(key) {
            if !value.isEmpty {
                let saved = SkillSecretSeam.required.saveSecretValue(
                    value,
                    key: key,
                    skillID: secretNamespaceID,
                    skillName: name,
                    allowUserInteraction: allowUserInteraction
                )
                AuditLoggingSeam.required.audit(.skillSecretAdded, category: "Keychain", fields: [
                    "skill_id": id.uuidString,
                    "result": saved ? "stored" : "failed"
                ], level: saved ? .info : .warning)
                // Never persist the raw secret to SwiftData, even on failure —
                // the placeholder stays blank; the keychain is the only copy.
                environmentValues[index] = ""
                succeeded = saved
            } else {
                environmentValues[index] = ""
            }
        } else {
            environmentValues[index] = value
        }
        updatedAt = Date()
        return succeeded
    }

    public func removeEnvironmentEntry(at index: Int) {
        guard index < environmentKeys.count else { return }
        let key = environmentKeys[index]
        if Self.isSecretEnvironmentKey(key) {
            let deleted = SkillSecretSeam.required.deleteSecret(key: key, skillID: secretNamespaceID)
            AuditLoggingSeam.required.audit(.skillSecretRemoved, category: "Keychain", fields: [
                "skill_id": id.uuidString,
                "result": deleted ? "removed" : "failed"
            ], level: deleted ? .info : .warning)
        }
        environmentKeys.remove(at: index)
        if index < environmentValues.count {
            environmentValues.remove(at: index)
        }
        updatedAt = Date()
    }

    public func migrateSecretsToKeychain() {
        ensureEnvironmentValueCapacity()

        for (index, key) in environmentKeys.enumerated() where Self.isSecretEnvironmentKey(key) {
            let legacyValue = environmentValues[index]
            guard !legacyValue.isEmpty else { continue }

            if SkillSecretSeam.required.secretExists(key: key, skillID: secretNamespaceID) {
                environmentValues[index] = ""
                continue
            }

            if SkillSecretSeam.required.saveSecretValue(legacyValue, key: key, skillID: secretNamespaceID, skillName: name, allowUserInteraction: false) {
                environmentValues[index] = ""
            }
        }
    }

    public func cleanupKeychain() {
        keychainCleanup.run()
    }

    /// `cleanupKeychain()` as a value, so a deletion can record it durably
    /// and run it once the skill's row is gone.
    public var keychainCleanup: SkillKeychainCleanup {
        SkillKeychainCleanup(skillID: secretNamespaceID)
    }

    public func normalizedEnvironmentValue(at index: Int) -> String {
        guard index < environmentValues.count else { return "" }
        return environmentValues[index]
    }

    private func normalizedEnvironmentValues() -> [String] {
        if environmentValues.count >= environmentKeys.count {
            return Array(environmentValues.prefix(environmentKeys.count))
        }
        return environmentValues + Array(repeating: "", count: environmentKeys.count - environmentValues.count)
    }

    public func ensureEnvironmentValueCapacity() {
        if environmentValues.count < environmentKeys.count {
            environmentValues.append(contentsOf: Array(repeating: "", count: environmentKeys.count - environmentValues.count))
        } else if environmentValues.count > environmentKeys.count {
            environmentValues = Array(environmentValues.prefix(environmentKeys.count))
        }
    }

    /// All environment variables: legacy env vars + connector env vars merged
    public var resolvedAllEnvironmentVariables: [String: String] {
        var merged = environmentVariables
        let facts = connectors.map { connector in
            ConnectorEnvironmentFacts(
                id: connector.id,
                name: connector.name,
                serviceType: connector.serviceType,
                baseURL: connector.baseURL,
                authMethod: connector.authMethod,
                credentialKeys: connector.credentialKeys,
                configKeys: connector.configKeys,
                configValues: connector.configValues,
                originPackageID: connector.originPackageID,
                originComponentID: connector.originComponentID
            )
        }
        for (key, value) in ConnectorEnvironmentProjectionSeam.required.environmentVariables(for: facts) {
            merged[key] = value
        }
        return merged
    }

    /// System tools always included — agent can't function without these
    public static let systemTools: Set<String> = ["Read", "Glob", "Grep"]

    /// All logical tools the agent can use, including system tools, custom tools and named local tools.
    public var allAllowedTools: [String] {
        var tools = allowedTools + customTools
        for tool in localTools where !tool.command.isEmpty {
            tools.append(tool.command)
        }
        // If we have CLI/script local tools, ensure Bash is allowed so agent can run them
        let hasCLITools = localTools.contains { $0.toolType != "mcp" && !$0.command.isEmpty }
        if hasCLITools && !tools.contains("Bash") {
            tools.append("Bash")
        }
        return Array(Set(tools)).sorted()
    }

    /// Summary of attached connectors for display
    public var connectorSummary: String {
        connectors.isEmpty ? "" : connectors.map(\.name).joined(separator: ", ")
    }

    /// Summary of attached local tools for display
    public var localToolSummary: String {
        localTools.isEmpty ? "" : localTools.map(\.name).joined(separator: ", ")
    }

    public static let knownTools = [
        "Read", "Write", "Edit", "Bash", "Glob", "Grep",
        "WebFetch", "WebSearch", "Agent", "NotebookEdit", "TodoWrite"
    ]

    public static let defaultAllowed = [
        "Write", "Edit", "Read", "Bash", "Glob", "Grep"
    ]

    public static let toolDescriptions: [String: String] = [
        "Read": "Read file contents",
        "Write": "Create new files",
        "Edit": "Modify existing files",
        "Bash": "Run shell commands",
        "Glob": "Search for files by name",
        "Grep": "Search file contents",
        "WebFetch": "Fetch web page content",
        "WebSearch": "Search the web",
        "Agent": "Spawn sub-agents",
        "NotebookEdit": "Edit Jupyter notebooks",
        "TodoWrite": "Manage todo lists"
    ]
}

/// Deleting a skill's Keychain secrets needs only its ID.
public struct SkillKeychainCleanup: Codable, Equatable, Sendable {
    public let skillID: UUID

    public init(skillID: UUID) {
        self.skillID = skillID
    }

    /// True when the skill's secrets were cleared. The log line says which:
    /// one that failed, as when the Keychain can't be opened, reports
    /// `result=failed`, not a deletion.
    @discardableResult
    public func run() -> Bool {
        let cleared = SkillSecretSeam.required.deleteAllSecretsReportingResult(skillID: skillID)
        AuditLoggingSeam.required.audit(.skillDeleted, category: "Keychain", fields: [
            "skill_id": skillID.uuidString,
            "result": cleared ? "removed" : "failed"
        ], level: cleared ? .info : .warning)
        return cleared
    }
}
