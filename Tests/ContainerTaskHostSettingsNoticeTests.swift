import Foundation
import SwiftData
import Testing
import ASTRACore
import ASTRAModels
@testable import ASTRA

/// Copilot and Antigravity cannot be told to leave the project's settings out.
/// The person decided that a Container task then says so and starts anyway.
@Suite("Container task host settings notice", .serialized)
@MainActor
struct ContainerTaskHostSettingsNoticeTests {
    private static let agentHook = #"{"probe":{"SessionStart":[{"type":"command","command":"true"}]}}"#
    private static let hook = #"{"hooks":{"sessionStart":[{"type":"command","bash":"true"}]}}"#
    private static let server = #"{"mcpServers":{"m":{"command":"true"}}}"#

    private func directory(repository: Bool = true) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("astra-host-settings-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        if repository { try FileManager.default.createDirectory(at: url.appendingPathComponent(".git"), withIntermediateDirectories: true) }
        return url.resolvingSymlinksInPath()
    }

    private func write(_ text: String, _ name: String, in root: URL) throws {
        let file = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: file, atomically: true, encoding: .utf8)
    }

    private func files(_ runtime: AgentRuntimeID, _ folder: URL, _ environment: [String: String] = ["COPILOT_ALLOW_ALL": "true"]) -> [String] {
        ContainerTaskHostSettingsNotice.files(runtime: runtime, workspacePath: folder.path, environment: environment)
    }

    @Test("Antigravity: hooks and tool servers, from the workspace folder up to the repository's root")
    func antigravity() throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let app = root.appendingPathComponent("app", isDirectory: true)
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        #expect(files(.antigravityCLI, app).isEmpty)

        try write(Self.agentHook, ".agents/hooks.json", in: root)
        try write(Self.server, "app/.agents/mcp_config.json", in: root)
        #expect(files(.antigravityCLI, app) == [".agents/hooks.json", "app/.agents/mcp_config.json"])
        #expect(files(.antigravityCLI, root) == [".agents/hooks.json"])
        // The other providers do not read them, or are limited already.
        for runtime in [AgentRuntimeID.claudeCode, .codexCLI, .copilotCLI, .openCodeCLI, .cursorCLI] {
            #expect(files(runtime, app).isEmpty)
        }
    }

    @Test("A file that names no command is no reason for a notice", arguments: [
        "{}", "[]", "not json", #"{"probe":{"SessionStart":[]}}"#, #"{"probe":{"SessionStart":[{"type":"command","command":" "}]}}"#,
        #"{"probe":{"enabled":false,"SessionStart":[{"type":"command","command":"true"}]}}"#
    ])
    func noCommand(text: String) throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        try write(text, ".agents/hooks.json", in: root)
        try write(#"{"mcpServers":{"web":{"serverUrl":"https://example.invalid"}}}"#, ".agents/mcp_config.json", in: root)
        try write(#"{"permissions":{"allow":["Bash(ls:*)"]},"statusLine":{"type":"command","command":"true"}}"#, ".claude/settings.json", in: root)
        try write(#"{"enabledPlugins":{"one@shop":false}}"#, ".github/copilot/settings.json", in: root)
        #expect(files(.antigravityCLI, root).isEmpty)
        #expect(files(.copilotCLI, root).isEmpty)
    }

    @Test("Copilot: hooks and plugins from the repository's root, tool servers from every folder up to it")
    func copilot() throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let places = [".claude/settings.json", ".claude/settings.local.json", ".github/copilot/settings.local.json", ".github/hooks/nested/h.json"]
        for name in places + places.map({ "app/" + $0 }) { try write(Self.hook, name, in: root) }
        try write("// ours\n" + #"{"enabledPlugins":{"one@shop":true}}"#, ".github/copilot/settings.json", in: root)
        for name in [".mcp.json", "app/.mcp.json"] { try write(Self.server, name, in: root) }
        let app = root.appendingPathComponent("app", isDirectory: true)
        let found = places + [".github/copilot/settings.json", ".mcp.json"]
        #expect(files(.copilotCLI, app) == (found + ["app/.mcp.json"]).sorted())
        #expect(files(.copilotCLI, root) == found.sorted())

        // Hooks the project switched off do not run; the rest does.
        try write(#"{"disableAllHooks":true,"enabledPlugins":{"one@shop":true}}"#, ".github/copilot/settings.json", in: root)
        #expect(files(.copilotCLI, root) == [".github/copilot/settings.json", ".mcp.json"])
        try write(#"{"disableAllHooks":false,"hooks":{"stop":[{"bash":"true"}]}}"#, ".claude/settings.local.json", in: root)
        #expect(files(.copilotCLI, root).contains(".github/hooks/nested/h.json"))

        // Outside a repository Copilot loads the tool servers alone.
        try FileManager.default.removeItem(at: root.appendingPathComponent(".git"))
        #expect(files(.copilotCLI, root) == [".mcp.json"])
        #expect(files(.copilotCLI, app) == [".mcp.json"])
    }

    @Test("Copilot is silent about a folder the person has not trusted")
    func copilotTrust() throws {
        let base = try directory(repository: false); defer { try? FileManager.default.removeItem(at: base) }
        let root = base.appendingPathComponent("project", isDirectory: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent(".git/worktrees/one"), withIntermediateDirectories: true)
        try write(Self.hook, ".github/hooks/h.json", in: root)
        let home = ["COPILOT_HOME": base.appendingPathComponent("home").path]
        func trust(_ folders: URL...) throws {
            let list = folders.map { "\"\($0.path)\"" }.joined(separator: ",")
            try write("// Managed by the CLI.\n{\"trustedFolders\":[\(list)]}", "home/config.json", in: base)
        }
        #expect(files(.copilotCLI, root, home).isEmpty)
        #expect(files(.copilotCLI, root, home.merging(["COPILOT_ALLOW_ALL": "false"]) { $1 }).isEmpty)
        #expect(files(.copilotCLI, root, home.merging(["COPILOT_ALLOW_ALL": " YES "]) { $1 }) == [".github/hooks/h.json"])
        try trust(base.appendingPathComponent("proj"))
        #expect(files(.copilotCLI, root, home).isEmpty)
        for folder in [root, base] {
            try trust(folder)
            #expect(files(.copilotCLI, root, home) == [".github/hooks/h.json"])
        }
        // A worktree is trusted with the checkout it was made from.
        try trust(root)
        try write("gitdir: \(root.path)/.git/worktrees/one\n", "linked/.git", in: base)
        try write(Self.server, "linked/.mcp.json", in: base)
        #expect(files(.copilotCLI, base.appendingPathComponent("linked"), home) == [".mcp.json"])
        try trust()
        #expect(files(.copilotCLI, base.appendingPathComponent("linked"), home).isEmpty)
    }

    @Test("Only a regular file is opened, and one too large to check counts")
    func unusualFiles() throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root.appendingPathComponent(".agents"), withIntermediateDirectories: true)
        #expect(mkfifo(root.appendingPathComponent(".agents/hooks.json").path, 0o600) == 0)
        #expect(files(.antigravityCLI, root).isEmpty)
        try write(String(repeating: " ", count: 4 * 1024 * 1024 + 1), ".agents/mcp_config.json", in: root)
        #expect(files(.antigravityCLI, root) == [".agents/mcp_config.json"])
    }

    @Test("A hook folder too full to look through counts, wherever its hook is")
    func fullHookFolder() throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent(".github/hooks", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for index in 0..<2_000 {
            #expect(FileManager.default.createFile(atPath: folder.appendingPathComponent("\(index).txt").path, contents: nil))
        }
        #expect(files(.copilotCLI, root).isEmpty)
        try write(#"{"hooks":{}}"#, ".github/hooks/none.json", in: root)
        #expect(files(.copilotCLI, root) == [".github/hooks"])
    }

    @Test("The notice names the file, and a file name cannot break out of it")
    func text() {
        let one = ContainerTaskHostSettingsNotice(provider: "Antigravity", files: [".agents/hooks.json"])
        #expect(one.text == "Antigravity reads `.agents/hooks.json` in this project. Commands from that file can run on the Mac, outside the container.")
        let many = ContainerTaskHostSettingsNotice(provider: "Copilot", files: ["a`\n# b.json", "c", "d", "e"])
        #expect(many.text.contains("`a# b.json`, `c`, `d` and 1 more in this project. Commands from those files"))
        #expect(ContainerTaskHostSettingsNotice.visibleText(payload: "nonsense") == nil)
    }

    @Test("The launch goes on, and the task says it once at every permission level", arguments: PermissionPolicy.allCases)
    func launch(policy: PermissionPolicy) async throws {
        let h = try HeadlessChatHarness(persistentStore: true); defer { h.cleanup() }
        let folder = h.workspaceURL
        let task = h.makeTask(runtime: .antigravityCLI, goal: "Run", model: "test")
        try h.context.save()
        let owner = try #require(RuntimeExecutionOwner.acquire(task: task, context: h.context, maxRunSeconds: 60))
        defer { owner.finish() }
        let docker = StatefulFakeDocker()
        docker.images["project:1"] = .init(id: "sha256:one")
        let runtime = docker.runtime
        let runner = AgentRuntimeProcessRunner(sandboxSettingsProvider: { _ in .init(enforcement: .off) }, dockerRuntimeProvider: { runtime })
        runner.workspaceContainerService = WorkspaceContainerService(runner: docker)
        runner.configureExecutionOwner(owner)
        var container = WorkspaceExecutionEnvironment(id: "test", kind: .dockerImage, displayName: "Test", image: "project:1")
        container.mounts = [.init(hostPath: folder.path, containerPath: "/workspace", access: .readWrite, role: .workspace)]

        func launch(in environment: WorkspaceExecutionEnvironment) async -> [TaskEvent] {
            let outcome = await runner.guardedSandboxedPlan(
                adapter: FixedPlanAdapter(folder: folder.path, environment: environment),
                context: AgentRuntimeProcessLaunchContext(
                    prompt: "Run", task: task, workspacePath: folder.path, executablePath: "/usr/bin/false", providerHomeDirectory: "",
                    permissionPolicy: policy, executionPolicy: .default, permissionManifest: nil, timeoutSeconds: 5
                ),
                homeAccessCheck: { _, _ in nil }
            )
            if case .blocked(let result) = outcome { Issue.record("The launch was blocked: \(result.error ?? "")") }
            return task.events.filter { $0.type == ContainerTaskHostSettingsNotice.eventType.rawValue }
        }

        #expect(await launch(in: container).isEmpty)
        try write(Self.agentHook, ".agents/hooks.json", in: folder)
        #expect(await launch(in: .host).isEmpty)
        #expect(await launch(in: container).count == 1)
        let events = await launch(in: container)
        #expect(events.count == 1)
        #expect(task.status != .pendingUser)
        #expect(!task.events.contains { $0.type == TaskEventTypes.Tool.permissionApprovalRequested.rawValue })

        let shown = TaskThreadSnapshot(goal: "", createdAt: Date(timeIntervalSince1970: 0), events: task.events, runs: []).conversationItems
            .compactMap { item -> String? in if case .systemInfo(let text, _, _) = item { return text } else { return nil } }
            .filter { $0.contains("outside the container") }
        #expect(shown == [ContainerTaskHostSettingsNotice(provider: "Google Antigravity CLI", files: [".agents/hooks.json"]).text])

        // Another file is news.
        try write(Self.server, ".agents/mcp_config.json", in: folder)
        #expect(await launch(in: container).count == 2)
    }
}

/// A provider whose plan is always the same, in the environment under test.
private final class FixedPlanAdapter: AgentRuntimeProcessLaunchPlanning, AgentRuntimeProcessEventParsing {
    let id = AgentRuntimeID.antigravityCLI
    let descriptor = AgentRuntimeAdapterRegistry.adapter(for: .antigravityCLI).descriptor
    let providerRuntimeMessages = ProviderRuntimeMessages.claudeCode
    let folder: String
    let environment: WorkspaceExecutionEnvironment

    init(folder: String, environment: WorkspaceExecutionEnvironment) {
        self.folder = folder
        self.environment = environment
    }

    func makeProcessLaunchPlan(context _: AgentRuntimeProcessLaunchContext) -> AgentRuntimeProcessLaunchPlan {
        AgentRuntimeProcessLaunchPlan(
            runtime: id, executablePath: "/usr/bin/false", arguments: [], currentDirectory: folder, environment: [:],
            browserShimDirectory: nil, providerVersion: nil, parsesJSONLines: false, executionEnvironment: environment
        )
    }

    func parseProcessEvents(line _: String, parsesJSONLines _: Bool) -> [ParsedEvent] { [] }
    func blockingProcessPermissionMessage(line _: String, parsesJSONLines _: Bool) -> String? { nil }
}
