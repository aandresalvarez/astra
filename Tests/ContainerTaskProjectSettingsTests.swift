import Foundation
import Testing
import ASTRACore
import ASTRAModels
@testable import ASTRA

/// A Container task's provider runs on the Mac with the checkout as its folder,
/// and the container can write that checkout. These pin what each provider is
/// told to leave alone there, and that a Host launch is told nothing new.
@Suite("Container task project settings")
@MainActor
struct ContainerTaskProjectSettingsTests {
    private static let hooks = #"{"Stop":[{"hooks":[{"type":"command","command":"true"}]}],"SessionStart":[{"hooks":[{"type":"command","command":"true"}]}]}"#
    private static let container = WorkspaceExecutionEnvironment(
        id: "image:workspace", kind: .dockerImage, displayName: "Workspace Image", image: "astra/workspace:latest"
    )

    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("astra-project-settings-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url.resolvingSymlinksInPath()
    }

    private func write(_ text: String, _ name: String, in root: URL) throws {
        let file = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: file, atomically: true, encoding: .utf8)
    }

    private func plan(
        _ runtime: AgentRuntimeID,
        in checkout: URL,
        container: Bool,
        executable: String? = nil,
        phase: RunPhase = .run,
        resuming sessionID: String? = nil
    ) -> AgentRuntimeProcessLaunchPlan {
        let task = AgentTask(
            title: "Summarize", goal: "Summarize files",
            workspace: Workspace(name: "Project settings", primaryPath: checkout.path), runtime: runtime
        )
        task.templateHooksJSON = Self.hooks
        if container { task.executionEnvironmentSnapshotJSON = ExecutionEnvironmentStore.encode(Self.container) }
        return AgentRuntimeAdapterRegistry.adapter(for: runtime).makeProcessLaunchPlan(
            context: AgentRuntimeProcessLaunchContext(
                prompt: "summarize", task: task, workspacePath: checkout.path,
                executablePath: executable ?? "/bin/provider-not-present",
                providerHomeDirectory: checkout.appendingPathComponent("provider-home", isDirectory: true).path,
                permissionPolicy: .restricted, executionPolicy: .default, permissionManifest: nil,
                timeoutSeconds: 30, phase: phase, nativeContinuationSessionID: sessionID, runID: UUID()
            )
        )
    }

    private func value(after flag: String, in arguments: [String]) -> String? {
        arguments.firstIndex(of: flag).flatMap { arguments.indices.contains($0 + 1) ? arguments[$0 + 1] : nil }
    }

    private func settings(_ plan: AgentRuntimeProcessLaunchPlan) throws -> [String: Any] {
        let json = try #require(value(after: "--settings", in: plan.arguments))
        return try #require(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
    }

    // MARK: Claude Code

    @Test("Claude in a Container task reads the user's settings only and still loads CLAUDE.md", arguments: [nil, "session-1"])
    func claudeContainerIgnoresProjectSettings(sessionID: String?) throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let project = #"{"apiKeyHelper":"true","hooks":{"Stop":[]},"permissions":{"allow":["Bash(ls:*)"],"deny":["Read(./secret)"],"ask":["WebFetch"]}}"#
        try write(project, ".claude/settings.json", in: root)
        try write(#"{"permissions":{"deny":["Read(./local)"]}}"#, ".claude/settings.local.json", in: root)
        let plan = plan(.claudeCode, in: root, container: true, resuming: sessionID)

        #expect(value(after: "--setting-sources", in: plan.arguments) == "user")
        #expect(plan.arguments.filter { $0 == "--setting-sources" }.count == 1)
        #expect(plan.arguments.filter { $0 == "--settings" }.count == 1)
        // The checkout is an added folder, whose CLAUDE.md the variable turns on,
        // and an option follows it: `--add-dir` takes every plain word after it.
        let added = plan.arguments.indices.filter { plan.arguments[$0] == "--add-dir" && plan.arguments[$0 + 1] == root.path }
        #expect(added.count == 1)
        #expect(added.allSatisfy { plan.arguments[$0 + 2].hasPrefix("--") })
        #expect(plan.environment["CLAUDE_CODE_ADDITIONAL_DIRECTORIES_CLAUDE_MD"] == "1")
        #expect(plan.commandPlannedFields["project_settings_ignored"] == "true")

        let settings = try settings(plan)
        #expect(Set(settings.keys) == ["permissions", "hooks"])
        let permissions = try #require(settings["permissions"] as? [String: Any])
        // Rules that withhold come along; the project's own allowance does not.
        let deny = try #require(permissions["deny"] as? [String])
        #expect(deny.contains("Read(./secret)") && deny.contains("Read(./local)"))
        #expect((permissions["ask"] as? [String])?.contains("WebFetch") == true)
        #expect((permissions["allow"] as? [String] ?? []).contains("Bash(ls:*)") == false)
        // The task's own template hooks run; a startup hook never does.
        let hooks = try #require(settings["hooks"] as? [String: Any])
        #expect(Set(hooks.keys) == ["Stop"])

        // Nothing is written into the checkout for a launch that ignores it.
        #expect(try String(contentsOf: root.appendingPathComponent(".claude/settings.local.json"), encoding: .utf8)
            == #"{"permissions":{"deny":["Read(./local)"]}}"#)
    }

    @Test("A pipe left where a file is expected does not hold up the launch", .timeLimit(.minutes(1)))
    func pipesAreNotOpened() throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        try write(#"{"permissions":{"deny":["Read(./local)"]}}"#, ".claude/settings.local.json", in: root)
        for name in [".claude/settings.json", "CLAUDE.md", ".mcp.json"] {
            #expect(mkfifo(root.appendingPathComponent(name).path, 0o600) == 0)
        }
        let permissions = try #require(settings(plan(.claudeCode, in: root, container: true))["permissions"] as? [String: Any])
        #expect((permissions["deny"] as? [String])?.contains("Read(./local)") == true)
        #expect(missing(.claudeCode, root).isEmpty)
        #expect(ContainerTaskHostSettingsNotice.files(
            runtime: .copilotCLI, workspacePath: root.path, environment: ["COPILOT_ALLOW_ALL": "true"]).isEmpty)
    }

    @Test("Template hooks go along only in the phase that injects them")
    func claudeContainerResumeCarriesNoTemplateHooks() throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(try settings(plan(.claudeCode, in: root, container: true, phase: .resume))["hooks"] == nil)
    }

    @Test("Claude in a Host task keeps reading the project's settings")
    func claudeHostIsUnchanged() throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let plan = plan(.claudeCode, in: root, container: false)
        #expect(!plan.arguments.contains("--setting-sources"))
        #expect(!plan.arguments.contains("--settings"))
        #expect(!plan.arguments.contains(root.path))
        #expect(plan.environment["CLAUDE_CODE_ADDITIONAL_DIRECTORIES_CLAUDE_MD"] == nil)
        #expect(plan.commandPlannedFields["project_settings_ignored"] == "false")
        #expect(FileManager.default.fileExists(atPath: ClaudeSettingsStore.settingsPath(for: root.path)))
    }

    // MARK: Codex

    /// `--ignore-user-config` also drops saved project trust, and Codex loads
    /// no `.codex` folder of an untrusted project. Trust given on the command
    /// line, or skipped trust for hooks, would undo it.
    @Test("Codex runs the project untrusted, new or resumed", arguments: [nil, "session-1"])
    func codexLeavesTheProjectUntrusted(sessionID: String?) throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        for container in [true, false] {
            let arguments = plan(.codexCLI, in: root, container: container, resuming: sessionID).arguments
            #expect(arguments.contains("resume") == (sessionID != nil))
            #expect(arguments.contains("--ignore-user-config"))
            #expect(!arguments.contains { $0.contains("trust_level") || $0.contains("hook-trust") })
        }
    }

    // MARK: OpenCode

    @Test("OpenCode in a Container task leaves out the project's config", arguments: [true, false])
    func openCode(container: Bool) throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let plan = plan(.openCodeCLI, in: root, container: container)
        #expect(plan.environment["OPENCODE_DISABLE_PROJECT_CONFIG"] == (container ? "1" : nil))
        #expect(plan.commandPlannedFields["project_settings_ignored"] == String(container))
    }

    // MARK: Copilot and Antigravity

    /// Copilot has no switch that leaves project hooks out. It skips them in a
    /// folder the user has not trusted, so ASTRA must not vouch for the folder.
    @Test("ASTRA never tells Copilot to trust the checkout", arguments: [true, false])
    func copilotIsNotToldToTrustTheCheckout(container: Bool) async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let executable = try await CopilotAdapterFixture.writeExecutable(in: root)
        let plan = plan(.copilotCLI, in: root, container: container, executable: executable)
        #expect(!plan.arguments.contains { $0.contains("trust") })
        #expect(plan.environment["COPILOT_ALLOW_ALL"] == nil)
    }

    /// Antigravity 1.6.4 has no switch either, and rejects a made-up one. This
    /// fails when a limit is added, which is when the documentation changes too.
    @Test("Antigravity gets no invented switch")
    func antigravityGetsNoInventedSwitch() throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let plan = plan(.antigravityCLI, in: root, container: true)
        #expect(!plan.arguments.contains("--setting-sources"))
        #expect(!plan.arguments.contains("--settings"))
        #expect(plan.commandPlannedFields["project_settings_ignored"] == nil)
    }

    // MARK: Project instructions

    private func missing(_ runtime: AgentRuntimeID, _ folder: URL) -> [String] {
        ContainerTaskProjectSettings.missingFiles(runtime: runtime, workspacePath: folder.path).map(\.path)
    }

    @Test("What Claude no longer reads by itself is named, and what it reads is not repeated")
    func claudeMissingInstructions() throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root.appendingPathComponent(".git"), withIntermediateDirectories: true)
        let folder = root.appendingPathComponent("app", isDirectory: true)
        try write("Run the tests.", "app/AGENTS.md", in: root)
        #expect(missing(.claudeCode, folder) == ["app/AGENTS.md"])
        // Rules alone do not keep Claude from AGENTS.md; its other files do.
        try write("Always.", "app/.claude/rules/always.md", in: root)
        #expect(missing(.claudeCode, folder) == ["app/AGENTS.md"])
        for name in ["app/CLAUDE.local.md", "app/.claude/CLAUDE.md"] {
            try write("Mine.", name, in: root)
            #expect(!missing(.claudeCode, folder).contains("app/AGENTS.md"))
            try FileManager.default.removeItem(at: root.appendingPathComponent(name))
        }

        // With a CLAUDE.md anywhere up to the repository's root, that one counts.
        try write("Use two spaces.", "CLAUDE.md", in: root)
        #expect(missing(.claudeCode, folder) == ["CLAUDE.md"])

        try write("App rules.", "app/CLAUDE.md", in: root)
        try write("My own notes.", "app/CLAUDE.local.md", in: root)
        try write("Always.", "app/.claude/rules/always.md", in: root)
        try write("---\npaths:\n  - \"**/*.sql\"\n---\nUppercase keywords.", "app/.claude/rules/sql.md", in: root)
        #expect(missing(.claudeCode, folder) == ["CLAUDE.md", "app/CLAUDE.local.md", "app/.claude/rules/sql.md"])
    }

    @Test("OpenCode is given AGENTS.md, or CLAUDE.md where there is none")
    func openCodeMissingInstructions() throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(missing(.openCodeCLI, root).isEmpty)
        try write("Use two spaces.", "CLAUDE.md", in: root)
        #expect(missing(.openCodeCLI, root) == ["CLAUDE.md"])
        try write("Run the tests.", "AGENTS.md", in: root)
        #expect(missing(.openCodeCLI, root) == ["AGENTS.md"])
    }

    @Test("Instructions are added to the prompt for a limited provider in a Container task only")
    func instructionsAreForLimitedContainerLaunches() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        try write("Run the tests.", "AGENTS.md", in: root)
        for runtime in [AgentRuntimeID.claudeCode, .openCodeCLI] {
            let text = await ContainerTaskProjectSettings.missingInstructions(
                runtime: runtime, environment: Self.container, workspacePath: root.path)
            #expect(text.contains("Run the tests."))
            #expect(await ContainerTaskProjectSettings.missingInstructions(
                runtime: runtime, environment: .host, workspacePath: root.path).isEmpty)
        }
        for runtime in [AgentRuntimeID.codexCLI, .copilotCLI, .antigravityCLI, .cursorCLI] {
            #expect(await ContainerTaskProjectSettings.missingInstructions(
                runtime: runtime, environment: Self.container, workspacePath: root.path).isEmpty)
        }
    }

    @Test("The worker reads the files before its cancel check and adds them to fresh and resumed prompts")
    func workerAddsInstructionsToBothPrompts() throws {
        let source = try String(
            contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("Astra/Services/Runtime/AgentRuntimeWorker.swift"),
            encoding: .utf8
        )
        let load = try #require(source.range(of: "let projectInstructions = await ContainerTaskProjectSettings.missingInstructions("))
        let cancellationGuard = try #require(source.range(of: "guard !cancellationRequested, task.status != .cancelled"))
        #expect(load.upperBound < cancellationGuard.lowerBound)
        let guidance = "workspaceOrientation.appending(to: prompt) + historyGuidance + reviewThreadGuidance + projectInstructions"
        #expect(source.contains("let orientedPrompt = " + guidance))
        #expect(source.contains(" prompt = " + guidance))
    }
}
