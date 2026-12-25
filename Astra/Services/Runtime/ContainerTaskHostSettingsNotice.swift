import Foundation
import ASTRACore
import ASTRAModels

/// Copilot and Antigravity run on the Mac for a Container task and have no
/// switch that leaves the project's settings out (`ContainerTaskProjectSettings`
/// has the ones that do). Where such a file names a command, ASTRA says so in
/// the conversation and starts the task: a notice, never a question.
struct ContainerTaskHostSettingsNotice: Codable, Equatable, Sendable {
    static let eventType: TaskEventType = "container.host_settings"

    var provider: String
    /// Relative to the repository's root, sorted.
    var files: [String]

    var text: String {
        // A container can choose a hook file's name.
        let names = files.map { "`" + $0.filter { !$0.isNewline && $0 != "`" } + "`" }
        let shown = names.prefix(3).joined(separator: ", ") + (names.count > 3 ? " and \(names.count - 3) more" : "")
        return "\(provider) reads \(shown) in this project. "
            + "Commands from \(files.count == 1 ? "that file" : "those files") can run on the Mac, outside the container."
    }

    static func decode(_ payload: String) -> Self? {
        try? JSONDecoder().decode(Self.self, from: Data(payload.utf8))
    }

    static func visibleText(payload: String) -> String? {
        decode(payload).flatMap { $0.files.isEmpty ? nil : $0.text }
    }

    /// The settings files whose commands the provider would run, sorted. The
    /// places are those Copilot 1.0.129 and Antigravity 1.6.4 were seen to
    /// use. `environment` is the provider's own, which says what Copilot trusts.
    static func files(runtime: AgentRuntimeID, workspacePath: String, environment: [String: String]) -> [String] {
        guard [.copilotCLI, .antigravityCLI].contains(runtime) else { return [] }
        let checkout = Checkout(workspacePath)
        let found = runtime == .copilotCLI
            ? copilotFiles(checkout, trust: CopilotTrust(environment: environment, mainCheckout: checkout.mainCheckout))
            : antigravityFiles(checkout)
        return Set(found.map { String(decoding: $0.utf8.dropFirst(checkout.root.utf8.count + 1), as: UTF8.self) }).sorted()
    }

    /// Asks nothing about trust, and reads every folder up to the root.
    private static func antigravityFiles(_ checkout: Checkout) -> [String] {
        checkout.folders.flatMap { folder in
            [
                (folder + "/.agents/hooks.json", { (hooks: [String: Any]) in
                    hooks.values.contains { ($0 as? [String: Any])?["enabled"] as? Bool != false && namesCommand($0) }
                }),
                (folder + "/.agents/mcp_config.json", { namesCommand($0["mcpServers"]) })
            ].filter { reads($0.0, where: $0.1) }.map(\.0)
        }
    }

    /// Hooks and plugins come from the repository's root and need a repository;
    /// tool servers come from every folder up to it.
    private static func copilotFiles(_ checkout: Checkout, trust: CopilotTrust) -> [String] {
        var found = checkout.folders.filter(trust.covers).map { $0 + "/.mcp.json" }
            .filter { reads($0) { namesCommand($0["mcpServers"]) } }
        guard checkout.isRepository, trust.covers(checkout.workspace) else { return found }
        let settings = [".github/copilot/settings.json", ".github/copilot/settings.local.json", ".claude/settings.json", ".claude/settings.local.json"]
            .map { checkout.root + "/" + $0 }
        // Which file wins is not documented, so one that says no keeps them on.
        let hooksAreOff = settings.contains { reads($0) { $0["disableAllHooks"] as? Bool == true } }
            && !settings.contains { reads($0) { $0["disableAllHooks"] as? Bool == false } }
        found += settings.filter {
            reads($0) { file in
                (!hooksAreOff && namesCommand(file["hooks"]))
                    // A plugin brings its own hooks and tool servers.
                    || (file["enabledPlugins"] as? [String: Any])?.values.contains { $0 as? Bool != false } == true
            }
        }
        if !hooksAreOff {
            let folder = checkout.root + "/.github/hooks"
            let hooks = jsonFiles(under: folder)
            found += hooks.files.filter { reads($0) { namesCommand($0["hooks"]) } }
            if !hooks.complete { found.append(folder) }
        }
        return found
    }

    /// `command`, or Copilot's `bash`, with something in it at any depth.
    private static func namesCommand(_ value: Any?) -> Bool {
        if let list = value as? [Any] { return list.contains { namesCommand($0) } }
        guard let object = value as? [String: Any] else { return false }
        return object.contains { key, value in
            if key == "command" || key == "bash", let text = value as? String {
                return !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
            return namesCommand(value)
        }
    }

    /// The container can write these files, so only a regular file is opened
    /// and one too large to check counts. Comments are allowed, as in the CLIs.
    private static func reads(_ path: String, where condition: ([String: Any]) -> Bool) -> Bool {
        let file = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        guard let data = data(at: file) else { return false }
        return data.count > sizeLimit || object(data).map(condition) ?? false
    }

    private static let sizeLimit = 4 * 1024 * 1024

    private static func data(at file: URL) -> Data? {
        try? HostFileAccessBroker().readRegularFile(at: file, upTo: sizeLimit + 1, intent: .explicitUserSelection)
    }

    private static func object(_ data: Data) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: data, options: .json5Allowed)) as? [String: Any]
    }

    /// Not complete when the folder holds more than ASTRA looks through, which
    /// counts like a file too large to check.
    private static func jsonFiles(under folder: String) -> (files: [String], complete: Bool) {
        let base = URL(fileURLWithPath: folder).resolvingSymlinksInPath()
        guard let entries = FileManager.default.enumerator(atPath: base.path) else { return ([], true) }
        var files: [String] = []
        var visited = 0
        while let entry = entries.nextObject() as? String {
            guard visited < 2_000 else { return (files, false) }
            visited += 1
            if entry.hasSuffix(".json") { files.append(folder + "/" + entry) }
        }
        return (files, true)
    }

    private struct Checkout {
        let workspace: String
        /// The nearest folder with a `.git`, or the workspace folder itself.
        let root: String
        let isRepository: Bool

        init(_ workspacePath: String) {
            let workspace = URL(fileURLWithPath: workspacePath).standardizedFileURL.resolvingSymlinksInPath().path
            let repository = FilePathForm.ancestors(of: workspace).dropLast()
                .first { FileManager.default.fileExists(atPath: $0 + "/.git") }
            self.workspace = workspace
            root = repository ?? workspace
            isRepository = repository != nil
        }

        /// From the workspace folder up to the root.
        var folders: [String] {
            FilePathForm.ancestors(of: workspace).prefix { $0 != root } + [root]
        }

        /// Copilot trusts a linked worktree when it trusts the checkout the
        /// worktree was made from.
        var mainCheckout: String? {
            let link = URL(fileURLWithPath: root + "/.git")
            guard let line = data(at: link).map({ String(decoding: $0, as: UTF8.self) }), line.hasPrefix("gitdir:") else { return nil }
            let target = line.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespacesAndNewlines)
            let entry = URL(fileURLWithPath: target, relativeTo: URL(fileURLWithPath: root, isDirectory: true)).standardizedFileURL
            let shared = entry.deletingLastPathComponent().deletingLastPathComponent()
            guard entry.deletingLastPathComponent().lastPathComponent == "worktrees", shared.lastPathComponent == ".git" else { return nil }
            return shared.deletingLastPathComponent().resolvingSymlinksInPath().path
        }
    }

    /// Copilot leaves project settings out of a folder the person has not
    /// trusted, so there is nothing to say about one.
    private struct CopilotTrust {
        private let all: Bool
        private let folders: [String]
        private let mainCheckout: String?

        init(environment: [String: String], mainCheckout: String?) {
            let allowAll = (environment["COPILOT_ALLOW_ALL"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            all = ["true", "1", "yes", "on", "y"].contains(allowAll)
            let home = environment["COPILOT_HOME"] ?? CopilotCLIRuntime.defaultHome()
            let config = data(at: URL(fileURLWithPath: home).appendingPathComponent("config.json")).flatMap(object)
            folders = (config?["trustedFolders"] as? [Any] ?? []).compactMap { $0 as? String }
                .map { URL(fileURLWithPath: $0).standardizedFileURL.resolvingSymlinksInPath().path }
            self.mainCheckout = mainCheckout
        }

        func covers(_ folder: String) -> Bool {
            all || [folder, mainCheckout].compactMap { $0 }.contains { path in
                FilePathForm.ancestors(of: path).contains { folders.contains($0) }
            }
        }
    }
}

extension AgentRuntimeProcessRunner {
    /// Looked at when the container is ready, because its setup can write the
    /// checkout too. Said once in a task for the same files.
    @MainActor
    func noteProjectSettingsThatRunOnTheMac(for plan: AgentRuntimeProcessLaunchPlan, context: AgentRuntimeProcessLaunchContext) async {
        guard ContainerTaskProjectSettings.areIgnored(in: plan.executionEnvironment), let executionOwner else { return }
        let runtime = plan.runtime
        let workspacePath = context.workspacePath
        let environment = plan.environment
        let files = await Task.detached(priority: .utility) {
            ContainerTaskHostSettingsNotice.files(runtime: runtime, workspacePath: workspacePath, environment: environment)
        }.value
        guard !files.isEmpty else { return }
        let notice = ContainerTaskHostSettingsNotice(
            provider: AgentRuntimeAdapterRegistry.adapter(for: runtime).descriptor.displayName, files: files
        )
        let type = ContainerTaskHostSettingsNotice.eventType
        guard !executionOwner.savedPayloads(type).contains(where: { ContainerTaskHostSettingsNotice.decode($0) == notice }) else { return }
        executionOwner.insertEvent(type, payload: notice)
        AppLogger.audit(.executionEnvironmentChanged, category: "Worker", taskID: context.taskSnapshot.id, fields: [
            "source": "container_host_settings", "runtime": runtime.rawValue,
            "run_id": context.runID?.uuidString ?? "", "file_count": String(files.count)
        ], level: .warning)
    }
}
