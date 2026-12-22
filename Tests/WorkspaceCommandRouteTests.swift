import Foundation
import SwiftData
import Testing
import ASTRACore
import ASTRAModels
import ASTRAPersistence
import WorkspaceToolSupport
@testable import ASTRA

/// Each provider has one way into a container, and everything ASTRA says and
/// records about a run names that one.
@Suite("Workspace command routes", .serialized)
@MainActor
struct WorkspaceCommandRouteTests {
    private static let environment = WorkspaceExecutionEnvironment(
        id: "test", kind: .dockerImage, displayName: "Project", image: "project:1",
        mounts: [ExecutionEnvironmentMount(hostPath: "/tmp/astra-route", containerPath: "/workspace", access: .readWrite, role: .workspace)]
    )
    private static let refused = AgentRuntimeCapabilityProfile.defaultProfile(
        for: .codexCLI, providerMCPPolicy: .serversDisabled(policyName: "Baseline")
    )
    private static let needsContainer = TaskRuntimeRequirementSet(
        hostControlTools: [], requiresDockerWorkspaceShell: true, requiresBrowserControl: false
    )

    private static func render(
        _ runtime: AgentRuntimeID, profile: AgentRuntimeCapabilityProfile? = nil, level: AgentPolicyLevel = .review
    ) throws -> RunPermissionManifest {
        let schema = ASTRASchema.current
        let container = try ModelContainer(
            for: schema, configurations: ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        )
        defer { withExtendedLifetime(container) {} }
        let workspace = Workspace(name: "Route", primaryPath: "/tmp/astra-route")
        let task = AgentTask(title: "Route", goal: "Run the tests", workspace: workspace, runtime: runtime)
        task.executionEnvironmentSnapshotJSON = ExecutionEnvironmentStore.encode(environment)
        let run = TaskRun(task: task)
        [workspace, task, run].forEach { (model: any PersistentModel) in container.mainContext.insert(model) }
        return AgentPolicyManifestService.recordPreflightManifest(
            task: task, run: run, runtime: runtime, model: "test", workspacePath: workspace.primaryPath, phase: "run",
            permissionPolicy: level == .autonomous ? .autonomous : .restricted, executionPolicy: .default,
            defaultPolicyLevelRaw: level.rawValue, capabilityPackages: [], contextText: "Run the tests",
            modelContext: container.mainContext
        )
    }

    // MARK: - Which route

    @Test("Every known provider has a route, and the ones that take a server keep it")
    func routeOfEachProvider() {
        let expected: [AgentRuntimeID: DockerWorkspaceShellRoute] = [
            .claudeCode: .mcp, .codexCLI: .mcp, .antigravityCLI: .commandLine, .openCodeCLI: .commandLine
        ]
        for (runtime, route) in expected {
            let profile = AgentRuntimeCapabilityProfile.defaultProfile(for: runtime)
            #expect(profile.dockerWorkspaceShellRoute == route, "\(runtime.rawValue)")
            #expect(blocks(runtime, profile).isEmpty, "\(runtime.rawValue)")
        }
        let copilot = AgentRuntimeCapabilityProfile.copilotProfile(supportsAdditionalMCPConfig: true)
        #expect(copilot.dockerWorkspaceShellRoute == .mcp)
        #expect(blocks(.copilotCLI, copilot).isEmpty)
        // A provider ASTRA learns about later has to be given a route here.
        #expect(Set(expected.keys).union([.copilotCLI, .cursorCLI]) == Set(AgentRuntimeAdapterRegistry.descriptors.map(\.id)))
    }

    @Test("Cursor has no way into the container yet, so its Container task is blocked as before")
    func cursorHasNoRelay() {
        let cursor = AgentRuntimeCapabilityProfile.defaultProfile(for: .cursorCLI)
        #expect(cursor.supportsHostControlCLIRelay)
        #expect(!cursor.supportsDockerWorkspaceCLIRelay)
        #expect(cursor.dockerWorkspaceShellRoute == nil)
        #expect(Self.environment.shellRouteRecord(for: cursor) != DockerWorkspaceShellRoute.commandLineRecord)
        #expect(blocks(.cursorCLI, cursor).contains(.missingDockerWorkspaceShell))
        let block = TaskRuntimeCompatibilityService.launchBlock(
            for: .cursorCLI, requirements: Self.needsContainer, incompatibilities: blocks(.cursorCLI, cursor), suggestedRuntime: .claudeCode
        )
        #expect(block.message == "Cursor cannot run commands in the project's container yet.")
        #expect(block.remediation.contains("Claude Code"))
        #expect(AgentRuntimeCapabilityProfile.dockerWorkspaceRelayRuntimes == [.antigravityCLI, .codexCLI, .openCodeCLI])
    }

    @Test("Codex whose organization refuses servers uses the command line instead of being blocked")
    func refusedCodex() {
        #expect(Self.refused.dockerWorkspaceShellRoute == .commandLine)
        #expect(blocks(.codexCLI, Self.refused).isEmpty)
    }

    @Test("A Copilot too old for either has no route, and the reason is named")
    func noRoute() {
        let old = AgentRuntimeCapabilityProfile.copilotProfile(supportsAdditionalMCPConfig: false)
        #expect(old.dockerWorkspaceShellRoute == nil)
        #expect(blocks(.copilotCLI, old).contains(.missingDockerWorkspaceShell))
    }

    private func blocks(_ runtime: AgentRuntimeID, _ profile: AgentRuntimeCapabilityProfile) -> [TaskRuntimeIncompatibility] {
        TaskRuntimeCompatibilityService.incompatibilities(runtime: runtime, requirements: Self.needsContainer, profile: profile, isRuntimeUsable: true)
    }

    @Test("The route is what the launch records")
    func routeRecord() {
        #expect(Self.environment.shellRouteRecord(for: .defaultProfile(for: .antigravityCLI)) == "astra_workspace_cli_relay")
        #expect(Self.environment.shellRouteRecord(for: Self.refused) == "astra_workspace_cli_relay")
        #expect(Self.environment.shellRouteRecord(for: .defaultProfile(for: .claudeCode)) == Self.environment.workspaceShellRoute)
        #expect(WorkspaceExecutionEnvironment.host.shellRouteRecord(for: .defaultProfile(for: .antigravityCLI))
            == WorkspaceExecutionEnvironment.host.workspaceShellRoute)
    }

    // MARK: - What the agent is told

    @Test("The prompt names the run's one route")
    func prompt() throws {
        let task = AgentTask(title: "Route", goal: "Run", workspace: Workspace(name: "Route", primaryPath: "/tmp/astra-route"))
        task.executionEnvironmentSnapshotJSON = ExecutionEnvironmentStore.encode(Self.environment)
        func text(_ profile: AgentRuntimeCapabilityProfile) throws -> String {
            try #require(AgentPromptExecutionEnvironmentSection.section(for: task, codeDir: "/tmp/astra-route", runtimeProfile: profile)).text
        }
        for profile in [AgentRuntimeCapabilityProfile.defaultProfile(for: .openCodeCLI), Self.refused] {
            let relay = try text(profile)
            #expect(relay.contains("astra-workspace exec -- "))
            #expect(relay.contains("astra-workspace job start"))
            #expect(!relay.contains("workspace_shell") && !relay.contains("mcp__astra_workspace") && !relay.contains("workspace_job_"))
        }
        let mcp = try text(.defaultProfile(for: .claudeCode))
        #expect(mcp.contains("workspace_shell") && !mcp.contains("astra-workspace exec"))
        // Cursor is not told about a helper it has no relay for.
        #expect(!(try text(.defaultProfile(for: .cursorCLI))).contains("astra-workspace"))
    }

    // MARK: - What is allowed

    @Test("A relay run keeps its shell, and its policy says how project commands run")
    func policyRender() throws {
        let ask = try Self.render(.openCodeCLI)
        #expect(DockerWorkspaceShellRoute.isCommandLine(in: ask.providerRender))
        #expect(ask.providerRender.askFirstTools.contains("Bash"))
        #expect(!ask.providerRender.deniedTools.contains("Bash"))
        #expect(ask.providerRender.diagnostics.contains { $0.id == "container.workspace-cli-relay" && $0.severity == .info })
        #expect(try Self.render(.antigravityCLI, level: .autonomous).providerRender.allowedTools.contains("Bash"))
        #expect(!DockerWorkspaceShellRoute.isCommandLine(in: try Self.render(.claudeCode).providerRender))
    }

    @Test("A command for the container is judged as the command it runs there")
    func policyGuard() {
        let manifest = runtimePolicyManifest(
            allowedTools: ["Read"], askFirstTools: ["Bash"], allowedShellPatterns: ["npm *"], deniedShellPatterns: ["rm *"],
            providerID: .openCodeCLI, runtimeSupportTools: [DockerWorkspaceShellRoute.supportTool]
        )
        let guardUnderTest = AgentRuntimePolicyGuard(manifest: manifest)
        func disposition(_ command: String) -> AgentRuntimePolicyGuard.CommandDisposition {
            guardUnderTest.disposition(toolName: "Bash", command: command)
        }
        #expect(disposition("astra-workspace exec -- 'npm test'") == .allowed)
        #expect(disposition("astra-workspace job tail j1") == .allowed)
        #expect(disposition("astra-workspace exec -- 'rm -rf build'") != .allowed)
        #expect(disposition("astra-workspace exec -- 'npm test'; curl https://example.test") != .allowed)
        #expect(disposition("astra-workspace job tail j1 && curl https://example.test") != .allowed)
        // A program of that name in the checkout is any program.
        #expect(disposition("./astra-workspace job tail j1") != .allowed)
        #expect(disposition(DockerWorkspaceMCPProjection.astraWorkspaceToolPath() + " job tail j1") == .allowed)
        // A U+00A0 before the name is part of it to the shell, and reaches the guard as written.
        func observed(_ command: String) -> AgentRuntimePolicyViolation? {
            guardUnderTest.violation(for: .toolUse(name: "Bash", id: "1", input: ["command": command]))
        }
        let helper = DockerWorkspaceMCPProjection.astraWorkspaceToolPath()
        #expect(observed(helper + " job tail j1") == nil)
        #expect(observed("\u{00A0}" + helper + " job tail j1") != nil)
        #expect(observed("/bin/sh -lc '\u{00A0}" + helper + " job tail j1'") != nil)
        // So does a carriage return, in the live decision too.
        #expect(observed("\r" + helper + " job tail j1") != nil)
        #expect(disposition("\u{00A0}" + helper + " job tail j1") != .allowed)
        #expect(disposition("\r" + helper + " job tail j1") != .allowed)
        // A denied pattern that names the call itself holds for it.
        let denying = AgentRuntimePolicyGuard(manifest: runtimePolicyManifest(
            allowedTools: ["Read"], askFirstTools: ["Bash"], allowedShellPatterns: ["npm *"],
            deniedShellPatterns: ["astra-workspace job cancel *"],
            providerID: .openCodeCLI, runtimeSupportTools: [DockerWorkspaceShellRoute.supportTool]
        ))
        #expect(denying.disposition(toolName: "Bash", command: "astra-workspace job cancel j1") != .allowed)
        #expect(denying.violation(for: .toolUse(name: "Bash", id: "2", input: ["command": "astra-workspace job cancel j1"])) != nil)
        #expect(denying.disposition(toolName: "Bash", command: "astra-workspace job tail j1") == .allowed)
    }

    @Test("Only a single call to the tool is read as a container command", arguments: [
        ("astra-workspace exec -- 'npm test | tail -5'", "npm test | tail -5"), (DockerWorkspaceMCPProjection.astraWorkspaceToolPath() + " exec ls", "ls"),
        ("/x/tools/astra-workspace exec ls", nil), ("./astra-workspace job status j1", nil),
        ("astra-workspace job start --label t -- 'make test'", "make test"), ("astra-workspace job wait j1", ""),
        ("/bin/zsh -lc \"astra-workspace exec -- 'npm test'\"", "npm test"),
        ("npm test", nil), ("astra-workspace exec -- ls && npm test", nil), ("astra-workspace bogus", nil), ("echo astra-workspace exec ls", nil)
    ] as [(String, String?)])
    func containerCommand(_ command: String, expected: String?) {
        #expect(DockerWorkspaceShellRoute.containerCommand(in: command) == expected)
    }

    @Test("What a relay command did outside the Mac is what its inner command did")
    func outsideActions() {
        #expect(AgentExternalActionObserver.recordedAction(in: "astra-workspace exec -- 'ls -la'") == nil)
        #expect(AgentExternalActionObserver.recordedAction(in: "astra-workspace job status j1") == nil)
        #expect(AgentExternalActionObserver.recordedAction(in: "astra-workspace exec -- 'curl -d x https://a.test'")
            == .command("curl -d x https://a.test"))
        #expect(AgentExternalActionObserver.recordedAction(in: "astra-workspace exec -- 'git push origin main'") == .push)
        // A job's start is not its end: the command, never the push.
        #expect(AgentExternalActionObserver.recordedAction(in: "astra-workspace job start -- 'git push origin main'")
            == .command("git push origin main"))
        #expect(AgentExternalActionObserver.recordedAction(in: "astra-workspace job start -- 'ls -la'") == nil)
    }

    // MARK: - The mark on a command that ran on the Mac

    @Test("A tool the container has, run on the Mac, is named once; everyday programs are not")
    func hostCommands() {
        let tools: Set<String> = ["npm", "node", "ls", "cat", "git", "python", "dbt"]
        func marked(_ commands: String...) -> [String] { WorkspaceHostCommandMark.tools(ranBy: commands, containerTools: tools) }
        #expect(marked("npm test", "CI=1 /usr/local/bin/npm run build", "cd app && python -V | cat") == ["npm", "python"])
        #expect(marked("/bin/zsh -lc 'npm test'") == ["npm"])
        #expect(marked("ls -la", "git status", "swift build", "echo npm").isEmpty)
        #expect(marked("astra-workspace exec -- 'npm test'", "cd app && astra-workspace exec -- 'dbt debug'").isEmpty)
    }

    @Test("The mark is one grey line, written once for the run")
    func markIsRecorded() throws {
        let harness = try HeadlessChatHarness(); defer { harness.cleanup() }
        let task = harness.makeTask(runtime: .openCodeCLI, goal: "Run the tests", model: "test")
        let run = TaskRun(task: task)
        harness.context.insert(run)
        for command in ["astra-workspace exec -- 'npm test'", "npm test"] {
            harness.context.insert(TaskEvent(task: task, type: TaskEventTypes.Tool.use.rawValue, payload: "Using tool: Bash: \(command)", run: run))
        }
        try harness.context.save()
        func marks() -> [TaskEvent] { task.events.filter { $0.type == WorkspaceHostCommandMark.eventType.rawValue } }

        // Nothing is known about the container: nothing is claimed.
        RunBoundaryDiscovery.recordWhatTheRunLeftForTheUser(task: task, run: run, modelContext: harness.context)
        #expect(marks().isEmpty)

        WorkspaceContainerToolList.note(["npm", "node"], runID: run.id)
        RunBoundaryDiscovery.recordWhatTheRunLeftForTheUser(task: task, run: run, modelContext: harness.context)
        RunBoundaryDiscovery.recordWhatTheRunLeftForTheUser(task: task, run: run, modelContext: harness.context)
        let mark = try #require(marks().first)
        #expect(marks().count == 1)
        let text = try #require(WorkspaceHostCommandMark.visibleText(payload: mark.payload))
        #expect(text.contains("Ran on the Mac") && text.contains("`npm`"))
        #expect(WorkspaceHostCommandMark.visibleText(payload: "nonsense") == nil)
    }

    // MARK: - The way in

    @Test("The provider finds the tool first on its PATH, with the run's own folder")
    func relayEnvironment() throws {
        let fixture = try WorkspaceToolCLITests.Fixture(); defer { fixture.remove() }
        let relay = try #require(WorkspaceCommandRelayBroker(configuration: fixture.configuration, helperPath: "/x/astra-workspace"))
        defer { relay.stop() }
        let environment = relay.environment(addedTo: ["PATH": "/usr/bin:/x/tools:/bin", "HOME": "/h"], toolsPath: "/x/tools")
        #expect(environment["PATH"] == "/x/tools:/usr/bin:/bin")
        #expect(environment["HOME"] == "/h")
        #expect(environment[WorkspaceCommandRelay.directoryKey] == relay.directory)
        #expect(FileManager.default.fileExists(atPath: relay.directory))
        // The container's settings stay with ASTRA.
        #expect(!environment.keys.contains { $0.hasPrefix("ASTRA_WORKSPACE_DOCKER") })
        relay.stop()
        #expect(!FileManager.default.fileExists(atPath: relay.directory))
    }

    @Test("The built helper, started below ASTRA, runs its command through ASTRA and answers as the command would")
    func roundTrip() async throws {
        let fixture = try WorkspaceToolCLITests.Fixture(); defer { fixture.remove() }
        let helper = try BuiltProductLocator.requiredExecutablePath(named: "astra-workspace")
        let relay = try #require(WorkspaceCommandRelayBroker(configuration: fixture.configuration, helperPath: helper, provider: getpid()))
        defer { relay.stop() }
        let environment = relay.environment(addedTo: [:], toolsPath: (helper as NSString).deletingLastPathComponent)

        // As a provider's shell would call it: by name, from a subfolder.
        let project = fixture.project.path
        let result = await ProcessBinaryRunner().run(
            path: "/bin/sh", args: ["-c", "cd '\(project)/sub' && astra-workspace exec -- 'make check' </dev/null"], timeout: 30, environment: environment
        )
        #expect(result.exitCode == 7)
        #expect(result.stdout == "out\n")
        #expect(result.stderr.contains("err"))
        #expect(fixture.log.contains("--workdir /workspace/sub ") && fixture.log.contains("make check"))
    }

    @Test("A launch on a relay opens it last, for that run only")
    func launchOpensTheRelay() async throws {
        let harness = try HeadlessChatHarness(); defer { harness.cleanup() }
        let task = harness.makeTask(runtime: .openCodeCLI, goal: "Run the tests", model: "test")
        task.executionEnvironmentSnapshotJSON = ExecutionEnvironmentStore.encode(Self.environment)
        let docker = StatefulFakeDocker().runtime
        let runID = UUID()
        let runner = AgentRuntimeProcessRunner(dockerRuntimeProvider: { docker })
        func plan(route: String) -> AgentRuntimeProcessLaunchPlan {
            AgentRuntimeProcessLaunchPlan(
                runtime: .openCodeCLI, executablePath: "/usr/bin/false", arguments: [], currentDirectory: "/tmp/astra-route",
                environment: ["PATH": "/usr/bin"], browserShimDirectory: nil, providerVersion: nil, parsesJSONLines: false,
                commandPlannedFields: ["shell_route": route], executionEnvironment: Self.environment
            )
        }
        let context = AgentRuntimeProcessLaunchContext(
            prompt: "Run", task: task, workspacePath: "/tmp/astra-route", executablePath: "/usr/bin/false", providerHomeDirectory: "",
            permissionPolicy: .restricted, executionPolicy: .default, permissionManifest: nil, timeoutSeconds: 5, runID: runID
        )
        guard case .plan(let relayed) = await runner.planWithWorkspaceRoute(plan(route: DockerWorkspaceShellRoute.commandLineRecord), context: context),
              case .plan(let ordinary) = await runner.planWithWorkspaceRoute(plan(route: "astra_workspace_mcp"), context: context) else {
            Issue.record("the launch was blocked"); return
        }
        let relay = try #require(relayed.workspaceCommandRelay)
        defer { relay.stop() }
        #expect(relayed.environment[WorkspaceCommandRelay.directoryKey] == relay.directory)
        #expect(relayed.environment["PATH"] == RuntimePathResolver.astraToolsPath + ":/usr/bin")
        #expect(ordinary.workspaceCommandRelay == nil && ordinary.environment == ["PATH": "/usr/bin"])
        // The container's tools are known before the provider starts, so the run's end finds them.
        #expect(WorkspaceContainerToolList.tools(for: runID) != nil)
    }

    @Test("A rendered MCP container run judges its container commands, not the host shell it withdrew")
    func mcpRunKeepsItsContainerShell() throws {
        let manifest = try Self.render(.claudeCode)
        #expect(manifest.providerRender.deniedTools.contains("Bash"))
        let shellTool = DockerWorkspaceMCPProjection.providerToolPermission(for: DockerWorkspaceMCPProjection.toolName)
        let violation = AgentRuntimePolicyGuard(manifest: manifest).violation(for: .toolUse(
            name: shellTool, id: "1", input: ["command": "pwd"]
        ))
        #expect(violation == nil || violation?.requiresApproval == true)
    }

    @Test("A closed relay takes no command, and the container's stop waits for one still running")
    func relayClosing() async throws {
        let name = "astra-gate-\(UUID().uuidString)"
        let gate = WorkspaceCommandRelayGate(container: name)
        WorkspaceCommandRelayGate.register(gate)
        let release = NSCondition()
        var released = false
        DispatchQueue.global().async {
            _ = gate.admitting {
                release.lock(); while !released { release.wait() }; release.unlock()
            }
        }
        var polls = 0
        while !gate.isBusy, polls < 200 { polls += 1; try await Task.sleep(nanoseconds: 10_000_000) }
        let busy = WorkspaceCommandRelayGate.closing(container: name)
        #expect(busy.count == 1)
        #expect(gate.admitting { 1 } == nil)
        #expect(await !WorkspaceCommandRelayGate.drained(busy, within: 0.2))
        release.lock(); released = true; release.broadcast(); release.unlock()
        #expect(await WorkspaceCommandRelayGate.drained(busy, within: 10))
        #expect(WorkspaceCommandRelayGate.closing(container: name).isEmpty)
    }

    @Test("A program that is not ASTRA's helper gets no answer, and a closed relay runs nothing")
    func refusedCallers() async throws {
        let fixture = try WorkspaceToolCLITests.Fixture(); defer { fixture.remove() }
        let helper = try BuiltProductLocator.requiredExecutablePath(named: "astra-workspace")
        let other = try #require(WorkspaceCommandRelayBroker(configuration: fixture.configuration, helperPath: "/x/other", provider: getpid()))
        let command = ["exec", "--timeout", "5", "--", "make check"]
        let refused = await ProcessBinaryRunner().run(path: helper, args: command, timeout: 60, environment: other.environment(addedTo: [:]))
        #expect(refused.exitCode != 0)
        other.stop()
        let closed = await ProcessBinaryRunner().run(path: helper, args: command, timeout: 60, environment: other.environment(addedTo: [:]))
        #expect(closed.exitCode != 0)
        #expect(!fixture.log.contains("make check"))
    }
}
