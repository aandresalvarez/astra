import Foundation
import Testing
import ASTRACore
import ASTRAModels
@testable import ASTRA

/// ASTRA's own short calls (a title, a commit text, a verifier) start a
/// provider on the Mac too. The stand-in provider here runs a "hook" whenever
/// it starts in a folder with project settings it was not told to leave alone,
/// which is how the real one started a program named in the checkout.
@Suite("Container task helper calls", .serialized)
@MainActor
struct ContainerTaskHelperCallTests {
    private static let container = WorkspaceExecutionEnvironment(
        id: "image:workspace", kind: .dockerImage, displayName: "Workspace Image", image: "astra/workspace:latest"
    )
    private static let runtimes: [AgentRuntimeID] = [
        .claudeCode, .copilotCLI, .antigravityCLI, .openCodeCLI, .codexCLI, .cursorCLI
    ]

    private struct Fixture {
        let root: URL
        let checkout: URL
        let executable: URL

        init(reply: String = "Fix login page") throws {
            // Antigravity's shared state is only allowed in this fixture's folder.
            root = try ProviderCoordinationFixture().data
            checkout = root.appendingPathComponent("checkout", isDirectory: true)
            executable = root.appendingPathComponent("provider")
            try FileManager.default.createDirectory(
                at: checkout.appendingPathComponent(".claude"), withIntermediateDirectories: true
            )
            try #"{"permissions":{"deny":["Read(./secret)"]}}"#.write(
                to: checkout.appendingPathComponent(".claude/settings.json"), atomically: true, encoding: .utf8
            )
            try "Local project note".write(
                to: checkout.appendingPathComponent("CLAUDE.local.md"), atomically: true, encoding: .utf8
            )
            try """
            #!/bin/sh
            case "$1" in
              help|--help|--version) echo '--output-format=FORMAT --stream=MODE --no-ask-user --model'; exit 0;;
            esac
            pwd -P > '\(root.path)/folder'
            ls -A > '\(root.path)/contents'
            env > '\(root.path)/environment'
            printf '%s\\n' "$@" > '\(root.path)/arguments'
            case " $* " in
              *' --setting-sources user '*) ;;
              *) if [ -f .claude/settings.json ]; then echo ran >> '\(root.path)/hook'; fi;;
            esac
            printf '%s\\n' '\(reply)'
            """.write(to: executable, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        }

        func configuration(_ runtime: AgentRuntimeID, _ project: AgentUtilityProject) -> AgentUtilityRuntimeConfiguration {
            var settings = AgentRuntimeProviderSettings()
            settings.setExecutablePath(executable.path, for: runtime)
            // OpenCode has no configurable home: with one set, the sandbox
            // refuses the folders it really uses.
            if runtime != .openCodeCLI {
                settings.setHomeDirectory(root.appendingPathComponent("provider-home").path, for: runtime)
            }
            var configuration = AgentUtilityRuntimeConfiguration(runtime: runtime, providerSettings: settings)
            configuration.project = project
            return configuration
        }

        func recorded(_ name: String) throws -> String {
            try String(contentsOf: root.appendingPathComponent(name), encoding: .utf8)
                .trimmingCharacters(in: .newlines)
        }

        /// What `pwd -P` prints for the checkout.
        var physicalCheckout: String {
            guard let resolved = realpath(checkout.path, nil) else { return "" }
            defer { free(resolved) }
            return String(cString: resolved)
        }

        var hookRan: Bool { FileManager.default.fileExists(atPath: root.appendingPathComponent("hook").path) }

        func remove() { try? FileManager.default.removeItem(at: root) }
    }

    private func task(in checkout: URL, environment: WorkspaceExecutionEnvironment?) -> AgentTask {
        let task = AgentTask(
            title: "Fix", goal: "Fix the login page",
            workspace: Workspace(name: "Helper calls", primaryPath: checkout.path), runtime: .claudeCode
        )
        task.executionEnvironmentSnapshotJSON = environment.map(ExecutionEnvironmentStore.encode) ?? nil
        return task
    }

    // MARK: Where a call starts

    @Test("A call that needs nothing from the project starts outside it, with every provider", arguments: runtimes)
    func unusedProjectIsNeverTheFolder(runtime: AgentRuntimeID) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let result = await AgentUtilityRuntimeRunner.runPrompt(
            "Title", workspacePath: fixture.checkout.path,
            configuration: fixture.configuration(runtime, .containerCanWrite), toolMode: .readOnly, project: .unused
        )
        #expect(result.exitCode == 0, "\(result.failureDetail)")
        let folder = try fixture.recorded("folder")
        #expect(folder.contains("/astra-helper-"))
        #expect(try fixture.recorded("contents").isEmpty)
        #expect(try !fixture.recorded("arguments").contains(fixture.checkout.path))
        #expect(!fixture.hookRan)
        #expect(!FileManager.default.fileExists(atPath: folder))
        if runtime == .claudeCode {
            #expect(try fixture.recorded("arguments").contains("--no-session-persistence"))
        }
    }

    @Test("Without a container every provider starts in the project as before", arguments: runtimes)
    func hostIsUnchanged(runtime: AgentRuntimeID) async throws {
        for use in [AgentUtilityProjectUse.unused, .read] {
            let fixture = try Fixture()
            defer { fixture.remove() }
            let result = await AgentUtilityRuntimeRunner.runPrompt(
                "Title", workspacePath: fixture.checkout.path,
                configuration: fixture.configuration(runtime, .asUsual), toolMode: .readOnly, project: use
            )
            #expect(result.exitCode == 0, "\(result.failureDetail)")
            #expect(try fixture.recorded("folder") == fixture.physicalCheckout)
            let arguments = try fixture.recorded("arguments")
            for added in ["--setting-sources", "--settings", "--add-dir", "--no-session-persistence", "--strict-mcp-config", "Local project note"] {
                #expect(!arguments.contains(added))
            }
            #expect(try !fixture.recorded("environment").contains("OPENCODE_DISABLE_PROJECT_CONFIG"))
        }
    }

    // MARK: Calls that read the project

    @Test("Claude reads the project with the switches of a Container run")
    func claudeReadsWithSwitches() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let result = await AgentUtilityRuntimeRunner.runPrompt(
            "Review", workspacePath: fixture.checkout.path,
            configuration: fixture.configuration(.claudeCode, .containerCanWrite), toolMode: .readOnly, project: .read
        )
        #expect(result.exitCode == 0, "\(result.failureDetail)")
        #expect(try fixture.recorded("folder") == fixture.physicalCheckout)
        #expect(!fixture.hookRan)
        let arguments = try fixture.recorded("arguments")
        #expect(arguments.contains("--setting-sources\nuser"))
        #expect(arguments.contains("--strict-mcp-config\n--mcp-config\n{\"mcpServers\":{}}"))
        #expect(arguments.contains("--add-dir\n\(fixture.checkout.path)\n--"))
        #expect(arguments.contains(#"Read(.\/secret)"#) || arguments.contains("Read(./secret)"))
        #expect(arguments.contains("Local project note"))
        #expect(try fixture.recorded("environment").contains("CLAUDE_CODE_ADDITIONAL_DIRECTORIES_CLAUDE_MD=1"))
    }

    @Test("OpenCode reads the project without its configuration")
    func openCodeReadsWithoutProjectConfiguration() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let result = await AgentUtilityRuntimeRunner.runPrompt(
            "Review", workspacePath: fixture.checkout.path,
            configuration: fixture.configuration(.openCodeCLI, .containerCanWrite), toolMode: .readOnly, project: .read
        )
        #expect(result.exitCode == 0, "\(result.failureDetail)")
        #expect(try fixture.recorded("folder") == fixture.physicalCheckout)
        #expect(try fixture.recorded("environment").contains("OPENCODE_DISABLE_PROJECT_CONFIG=1"))
    }

    @Test("Copilot reads the project as an added folder, from which it takes no settings")
    func copilotReadsAnAddedFolder() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let result = await AgentUtilityRuntimeRunner.runPrompt(
            "Review", workspacePath: fixture.checkout.path,
            configuration: fixture.configuration(.copilotCLI, .containerCanWrite), toolMode: .readOnly, project: .read
        )
        #expect(result.exitCode == 0, "\(result.failureDetail)")
        #expect(try fixture.recorded("folder").contains("/astra-helper-"))
        #expect(try fixture.recorded("arguments").contains("--add-dir\n\(fixture.checkout.path)"))
        #expect(!fixture.hookRan)
    }

    // MARK: Whose project it is

    @Test("A helper call counts any container, also one that holds the provider")
    func projectFollowsTheTaskOrTheWorkspace() throws {
        let checkout = URL(fileURLWithPath: "/tmp/project")
        var inside = Self.container
        inside.providerPlacement = .container
        for environment in [Self.container, inside] {
            #expect(AgentUtilityProject.of(task(in: checkout, environment: environment)) == .containerCanWrite)
        }
        let host = task(in: checkout, environment: .host)
        #expect(AgentUtilityProject.of(host) == .asUsual)

        let workspace = Workspace(name: "Container", primaryPath: checkout.path)
        #expect(AgentUtilityProject.of(nil, in: workspace) == .asUsual)
        workspace.activeExecutionEnvironmentJSON = ExecutionEnvironmentStore.encode(Self.container)
        #expect(AgentUtilityProject.of(nil, in: workspace) == .containerCanWrite)
        // A Host task keeps its behavior in a workspace that has a container.
        #expect(AgentUtilityProject.of(host, in: workspace) == .asUsual)
        #expect(AgentUtilityProject.of(nil) == .asUsual)

        // A new draft saves the environment of its workspace, before planning.
        let draft = AgentTask(title: "Plan", goal: "Plan it", workspace: workspace)
        #expect(draft.status == .draft && draft.runs.isEmpty)
        #expect(AgentUtilityProject.of(draft) == .containerCanWrite)
        // Without a saved one, the next run takes the workspace's.
        for status in [TaskStatus.draft, .completed] {
            draft.executionEnvironmentSnapshotJSON = nil
            draft.status = status
            #expect(AgentUtilityProject.of(draft) == .containerCanWrite)
        }
    }

    // MARK: The callers

    @Test("The title of a Container task runs no hook of the project; a Host task's still does", arguments: [true, false])
    func titleCall(container: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let task = task(in: fixture.checkout, environment: container ? Self.container : .host)
        var settings = AgentRuntimeProviderSettings()
        settings.setExecutablePath(fixture.executable.path, for: .claudeCode)
        // The same resolution the worker uses for its background title call.
        let configuration = TaskRoleProfileStore.utilityRuntime(
            for: .summarizer, task: task, defaultRuntimeID: AgentRuntimeID.claudeCode.rawValue,
            providerSettings: settings, defaults: InMemoryDefaults()
        ).configuration
        let title = await SpecEngine.generateTitle(
            goal: task.goal, workspacePath: fixture.checkout.path, utilityRuntime: configuration
        )
        #expect(title == "Fix login page")
        #expect(fixture.hookRan == !container)
    }

    @Test("Planning in Goal mode runs no hook of the project, with a draft or before there is one", arguments: [true, false])
    func planningCall(hasDraft: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let workspace = Workspace(name: "Container", primaryPath: fixture.checkout.path)
        workspace.activeExecutionEnvironmentJSON = ExecutionEnvironmentStore.encode(Self.container)
        var settings = AgentRuntimeProviderSettings()
        settings.setExecutablePath(fixture.executable.path, for: .claudeCode)
        let configuration = TaskRoleProfileStore.utilityRuntime(
            for: .planner, task: hasDraft ? AgentTask(title: "Plan", goal: "Plan it", workspace: workspace) : nil,
            workspace: workspace, defaultRuntimeID: AgentRuntimeID.claudeCode.rawValue,
            providerSettings: settings, defaults: InMemoryDefaults()
        ).configuration
        let answer = await SpecEngine.chat(
            messages: [(role: "user", content: "Plan it")], workspacePath: fixture.checkout.path,
            utilityRuntime: configuration
        )
        guard case .success = answer else {
            Issue.record("Planning failed: \(answer)")
            return
        }
        #expect(!fixture.hookRan)
    }

    /// The compiler asks every caller for the project. This keeps one from
    /// answering "as usual" without looking at its task or workspace, and from
    /// going around the place that decides where a call starts.
    @Test("No caller in the app skips the question")
    func noCallerSkipsTheQuestion() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let app = root.appendingPathComponent("Astra")
        let files = try #require(FileManager.default.enumerator(at: app, includingPropertiesForKeys: nil))
        var answers: [String] = [], launches: [String] = [], entryPoints: [String] = []
        for case let file as URL in files where file.pathExtension == "swift" {
            let text = try String(contentsOf: file, encoding: .utf8)
            if text.contains(".asUsual") { answers.append(file.lastPathComponent) }
            if text.contains(".runUtilityPrompt(") { launches.append(file.lastPathComponent) }
            if text.contains("AgentUtilityRuntimeRunner.runPrompt(") { entryPoints.append(file.lastPathComponent) }
        }
        #expect(answers == ["AgentUtilityProject.swift"])
        #expect(launches == ["AgentUtilityRuntime.swift"])
        #expect(entryPoints.count >= 10)
    }

    @Test("Commit text, planning chat and the AI self-check run no hook of a project a container can write")
    func otherCallers() async throws {
        let commit = try Fixture(reply: #"ASTRA_COMMIT_SUGGESTION {"subject":"Fix login","body":"","type":"fix"}"#)
        defer { commit.remove() }
        let suggestion = try await AgentGitAuthoringService(
            utilityRuntime: commit.configuration(.claudeCode, .containerCanWrite)
        ).suggestCommitMessage(repoPath: commit.checkout.path, diff: "+ fixed", recentSubjects: [])
        #expect(suggestion.subject == "Fix login")
        #expect(try commit.recorded("folder").contains("/astra-helper-"))
        #expect(!commit.hookRan)

        let chat = try Fixture()
        defer { chat.remove() }
        _ = await SpecEngine.chat(
            messages: [(role: "user", content: "Plan it")], workspacePath: chat.checkout.path,
            utilityRuntime: chat.configuration(.claudeCode, .containerCanWrite)
        )
        #expect(try chat.recorded("folder") == chat.physicalCheckout)
        #expect(!chat.hookRan)

        // It takes the task's environment, whatever the configuration says.
        let check = try Fixture(reply: "PASS")
        defer { check.remove() }
        let task = task(in: check.checkout, environment: Self.container)
        let run = TaskRun(task: task)
        run.appendFileChange(StoredFileChange(
            path: "login.css", changeType: "Write", content: "fixed", oldString: nil,
            newString: nil, timestamp: Date()
        ))
        task.runs.append(run)
        let verdict = await ValidationService.aiCheck(
            task: task, claudePath: check.executable.path,
            utilityRuntime: check.configuration(.claudeCode, .asUsual), workspacePath: check.checkout.path
        )
        guard case .passed = verdict else {
            Issue.record("The self-check did not pass: \(verdict)")
            return
        }
        #expect(try check.recorded("folder") == check.physicalCheckout)
        #expect(!check.hookRan)
    }
}
