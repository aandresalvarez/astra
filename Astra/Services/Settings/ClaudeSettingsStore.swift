import Foundation
import ASTRACore

enum ClaudeSettingsStore {
    private static let astraMetadataKey = "_astra_policy"

    static func settingsDirectory(for workspacePath: String) -> String {
        guard !workspacePath.isEmpty else { return "" }
        return (workspacePath as NSString).appendingPathComponent(".claude")
    }

    static func settingsPath(for workspacePath: String) -> String {
        let directory = settingsDirectory(for: workspacePath)
        guard !directory.isEmpty else { return "" }
        return (directory as NSString).appendingPathComponent("settings.local.json")
    }

    @discardableResult
    static func ensureSubAgentPermissions(
        at workspacePath: String,
        policy: PermissionPolicy,
        allowedTools: [String],
        fileManager: FileManager = .default
    ) -> Bool {
        let perms = policy.subAgentPermissions(allowedTools: allowedTools)
        guard let permissions = perms.first else { return false }

        var settings = loadSettings(workspacePath: workspacePath, fileManager: fileManager)
        var mergedPermissions = settings["permissions"] as? [String: Any] ?? [:]
        for (key, value) in permissions {
            mergedPermissions[key] = value
        }
        // Every Claude launch in a checkout reaches this file, and read-only
        // runs share the checkout. One whose permissions the file already
        // carries leaves it alone, so sibling launches with the same policy
        // never rewrite it under each other.
        if settings[astraMetadataKey] != nil,
           let existing = settings["permissions"] as? NSDictionary,
           existing.isEqual(to: mergedPermissions) {
            return true
        }
        settings["permissions"] = mergedPermissions
        settings[astraMetadataKey] = [
            "version": 1,
            "managedPermissions": true,
            "updatedAt": ISO8601DateFormatter().string(from: Date())
        ]
        return writeSettings(settings, workspacePath: workspacePath, fileManager: fileManager)
    }

    static func configOwnership(at workspacePath: String, fileManager: FileManager = .default) -> PolicyConfigOwnership {
        let settings = loadSettings(workspacePath: workspacePath, fileManager: fileManager)
        guard !settings.isEmpty else { return .generated }

        let hasASTRAMetadata = settings[astraMetadataKey] != nil
        let hasPermissions = settings["permissions"] != nil
        let userOwnedKeys = Set(settings.keys).subtracting([astraMetadataKey, "permissions", "hooks"])

        if hasASTRAMetadata {
            return userOwnedKeys.isEmpty ? .generated : .mixed
        }
        if hasPermissions {
            return userOwnedKeys.isEmpty ? .userOverride : .mixed
        }
        return .mixed
    }

    static func existingConfigSummary(at workspacePath: String, fileManager: FileManager = .default) -> String? {
        let settings = loadSettings(workspacePath: workspacePath, fileManager: fileManager)
        guard !settings.isEmpty else { return nil }

        var parts: [String] = []
        if let permissions = settings["permissions"] as? [String: Any] {
            let allowCount = (permissions["allow"] as? [Any])?.count ?? 0
            let denyCount = (permissions["deny"] as? [Any])?.count ?? 0
            parts.append("permissions allow=\(allowCount) deny=\(denyCount)")
        }
        if let hooks = settings["hooks"] as? [String: Any] {
            parts.append("hooks=\(hooks.keys.count)")
        }
        let extraKeys = settings.keys
            .filter { ![astraMetadataKey, "permissions", "hooks"].contains($0) }
            .sorted()
        if !extraKeys.isEmpty {
            parts.append("preserved keys: \(extraKeys.joined(separator: ", "))")
        }
        return parts.isEmpty ? "Existing Claude settings detected" : parts.joined(separator: "; ")
    }

    static func generatedConfigPreview(policy: PermissionPolicy, allowedTools: [String]) -> String {
        let permissions = policy.subAgentPermissions(allowedTools: allowedTools).first ?? [:]
        let settings: [String: Any] = [
            "permissions": permissions,
            astraMetadataKey: [
                "version": 1,
                "managedPermissions": true
            ]
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: settings, options: [.prettyPrinted, .sortedKeys]),
              let string = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return string
    }

    /// What ASTRA writes into the checkout's settings for a launch, for one that
    /// does not read them (`ContainerTaskProjectSettings`): the permissions, and
    /// the task's template hooks in the phase that injects them. The project's
    /// own `deny` and `ask` rules come along, since a rule that only withholds
    /// is safe to take from the checkout. Nil when there is nothing to say.
    static func launchSettingsJSON(
        workspacePath: String,
        policy: PermissionPolicy,
        allowedTools: [String],
        templateHooksJSON: String,
        fileManager: FileManager = .default
    ) -> String? {
        var settings: [String: Any] = [:]
        var permissions = policy.subAgentPermissions(allowedTools: allowedTools).first ?? [:]
        let project = ["settings.json", "settings.local.json"].compactMap { name in
            let path = (settingsDirectory(for: workspacePath) as NSString).appendingPathComponent(name)
            // A container can write these files, also while they are read.
            let data = try? HostFileAccessBroker(fileManager: fileManager).readRegularFile(
                at: URL(fileURLWithPath: path), upTo: 1024 * 1024,
                intent: .astraManagedStorage(root: URL(fileURLWithPath: workspacePath, isDirectory: true)))
            return data.flatMap(parseSettings)?["permissions"] as? [String: Any]
        }
        for key in ["deny", "ask"] {
            let rules = project.flatMap { $0[key] as? [String] ?? [] }
            if !rules.isEmpty { permissions[key] = (permissions[key] as? [String] ?? []) + rules }
        }
        if !permissions.isEmpty { settings["permissions"] = permissions }
        let hooks = injectableHooks(templateHooksJSON)
        if !hooks.isEmpty { settings["hooks"] = hooks }
        guard !settings.isEmpty,
              let data = try? JSONSerialization.data(withJSONObject: settings, options: [.sortedKeys]) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// Hook event types ASTRA's template editor can author (mirrors
    /// `TaskTemplate.TemplateHooks` CodingKeys). Any other type in a template's
    /// raw JSON — notably a startup hook like `SessionStart` — is not injected.
    private static let injectableHookTypes: Set<String> = [
        "PreToolUse", "PostToolUse", "Stop", "Notification"
    ]

    private static func hasHookObject(_ hooksJSON: String) -> Bool {
        !hooksJSON.isEmpty && hooksJSON != "{}"
            && (try? JSONSerialization.jsonObject(with: Data(hooksJSON.utf8))) is [String: Any]
    }

    /// The template hooks a launch may carry.
    private static func injectableHooks(_ hooksJSON: String) -> [String: [[String: Any]]] {
        let hooks = (try? JSONSerialization.jsonObject(with: Data(hooksJSON.utf8))) as? [String: Any] ?? [:]
        var injectable: [String: [[String: Any]]] = [:]
        for (hookType, entries) in hooks {
            // Only inject the hook types ASTRA's editor models. A raw/imported
            // template could otherwise smuggle in a startup hook (e.g. SessionStart)
            // that aborts the Claude Code session before any response is produced.
            guard injectableHookTypes.contains(hookType) else {
                AppLogger.warning(
                    "Dropped unsupported template hook type '\(hookType)' before launch.",
                    category: "ClaudeSettings"
                )
                continue
            }
            if let entries = entries as? [[String: Any]] { injectable[hookType] = entries }
        }
        return injectable
    }

    static func injectTemplateHooks(
        hooksJSON: String,
        workspacePath: String,
        fileManager: FileManager = .default
    ) -> Data? {
        guard hasHookObject(hooksJSON) else { return nil }

        let path = settingsPath(for: workspacePath)
        guard !path.isEmpty else { return nil }
        let backup = readSettingsData(at: path, workspacePath: workspacePath, fileManager: fileManager)
        var settings = loadSettings(workspacePath: workspacePath, fileManager: fileManager)

        var existingHooks = settings["hooks"] as? [String: [[String: Any]]] ?? [:]
        for (hookType, entries) in injectableHooks(hooksJSON) {
            existingHooks[hookType, default: []] += entries.map { entry in
                var taggedEntry = entry
                taggedEntry["_astra_template"] = true
                return taggedEntry
            }
        }
        settings["hooks"] = existingHooks

        guard writeSettings(settings, workspacePath: workspacePath, fileManager: fileManager) else {
            return nil
        }
        return backup
    }

    static func restoreTemplateHooks(
        hooksJSON: String,
        workspacePath: String,
        backup: Data?,
        fileManager: FileManager = .default
    ) {
        guard backup != nil || !hooksJSON.isEmpty else { return }
        guard hooksJSON != "{}", !hooksJSON.isEmpty else { return }

        let path = settingsPath(for: workspacePath)
        guard !path.isEmpty else { return }

        var settings = loadSettings(workspacePath: workspacePath, fileManager: fileManager)
        if let backup,
           let backupSettings = parseSettings(data: backup) {
            if settings.isEmpty {
                settings = backupSettings
            } else if let originalHooks = backupSettings["hooks"] {
                settings["hooks"] = originalHooks
            } else {
                settings.removeValue(forKey: "hooks")
            }
        } else {
            removeTemplateHooks(from: &settings)
        }

        if settings.isEmpty {
            try? fileManager.removeItem(atPath: path)
        } else {
            _ = writeSettings(settings, workspacePath: workspacePath, fileManager: fileManager)
        }
    }

    static func loadSettings(
        workspacePath: String,
        fileManager: FileManager
    ) -> [String: Any] {
        let path = settingsPath(for: workspacePath)
        guard !path.isEmpty,
              let data = readSettingsData(at: path, workspacePath: workspacePath, fileManager: fileManager),
              let settings = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return [:]
        }
        return settings
    }

    private static func readSettingsData(
        at path: String,
        workspacePath: String,
        fileManager: FileManager
    ) -> Data? {
        let workspaceRoot = URL(fileURLWithPath: workspacePath, isDirectory: true)
        let settingsURL = URL(fileURLWithPath: path)
        let broker = HostFileAccessBroker(fileManager: fileManager)
        return try? broker.readData(
            at: settingsURL,
            intent: .astraManagedStorage(root: workspaceRoot)
        )
    }

    private static func parseSettings(data: Data) -> [String: Any]? {
        try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    private static func removeTemplateHooks(from settings: inout [String: Any]) {
        guard var hooks = settings["hooks"] as? [String: [[String: Any]]] else { return }
        for (hookType, entries) in hooks {
            let filtered = entries.filter { entry in
                (entry["_astra_template"] as? Bool) != true
            }
            if filtered.isEmpty {
                hooks.removeValue(forKey: hookType)
            } else {
                hooks[hookType] = filtered
            }
        }

        if hooks.isEmpty {
            settings.removeValue(forKey: "hooks")
        } else {
            settings["hooks"] = hooks
        }
    }

    private static func writeSettings(
        _ settings: [String: Any],
        workspacePath: String,
        fileManager: FileManager
    ) -> Bool {
        let directory = settingsDirectory(for: workspacePath)
        let path = settingsPath(for: workspacePath)
        guard !directory.isEmpty, !path.isEmpty else { return false }
        try? fileManager.createDirectory(atPath: directory, withIntermediateDirectories: true)
        guard let data = try? JSONSerialization.data(
            withJSONObject: settings,
            options: [.prettyPrinted, .sortedKeys]
        ) else {
            return false
        }
        do {
            // Replaced in one step, so a provider that starts while a sibling
            // launch rewrites the file reads the old or the new settings,
            // never a partial one. A symlinked settings file keeps its link.
            try replaceAtomically(URL(fileURLWithPath: path).resolvingSymlinksInPath(), with: data, fileManager: fileManager)
            return true
        } catch {
            return false
        }
    }

    /// Writes `data` beside `target` and swaps it in. An existing file keeps
    /// its permissions, ACL and extended attributes: a plain atomic write
    /// replaces the file with a new one in the process's default mode, which
    /// would loosen a settings file its owner had restricted. The staged copy
    /// is created owner-only before any byte is written and takes the old
    /// permissions before the swap, so the settings are never readable more
    /// widely than the file they replace.
    private static func replaceAtomically(_ target: URL, with data: Data, fileManager: FileManager) throws {
        guard fileManager.fileExists(atPath: target.path) else {
            try data.write(to: target, options: .atomic)
            return
        }
        let staged = target.deletingLastPathComponent()
            .appendingPathComponent(".\(target.lastPathComponent).astra-\(UUID().uuidString)")
        let descriptor = open(staged.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard descriptor >= 0 else { throw CocoaError(.fileWriteNoPermission) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: false)
        do {
            defer { try? handle.close() }
            try handle.write(contentsOf: data)
            if let permissions = try fileManager.attributesOfItem(atPath: target.path)[.posixPermissions] as? NSNumber,
               fchmod(descriptor, mode_t(permissions.uint16Value)) != 0 {
                throw CocoaError(.fileWriteNoPermission)
            }
        } catch {
            try? fileManager.removeItem(at: staged)
            throw error
        }
        do {
            _ = try fileManager.replaceItemAt(target, withItemAt: staged)
        } catch {
            try? fileManager.removeItem(at: staged)
            throw error
        }
    }
}
