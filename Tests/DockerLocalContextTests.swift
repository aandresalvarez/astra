import Foundation
import Testing
import ASTRACore
import ASTRAModels
@testable import ASTRA

/// "Local Docker" is decided by where the connection goes, not by what the
/// context is called. Each local product names its context differently.
struct DockerLocalContextTests {
    struct Connection: Sendable, CustomTestStringConvertible {
        var context: String
        var endpoint: String
        var testDescription: String { "\(context) -> \(endpoint)" }
    }

    static let localConnections = [
        Connection(context: "default", endpoint: "unix:///var/run/docker.sock"),
        Connection(context: "desktop-linux", endpoint: "unix:///Users/me/.docker/run/docker.sock"),
        Connection(context: "colima", endpoint: "unix:///Users/me/.colima/default/docker.sock"),
        Connection(context: "colima-work", endpoint: "unix:///Users/me/.colima/work/docker.sock"),
        Connection(context: "orbstack", endpoint: "unix:///Users/me/.orbstack/run/docker.sock"),
        Connection(context: "rancher-desktop", endpoint: "unix:///Users/me/.rd/docker.sock"),
        Connection(
            context: "podman-machine-default",
            endpoint: "unix:///Users/me/.local/share/containers/podman/machine/podman.sock"
        )
    ]

    static let remoteConnections = [
        Connection(context: "build-box", endpoint: "tcp://10.0.0.5:2376"),
        Connection(context: "build-box", endpoint: "ssh://dev@build.example.com"),
        // `DOCKER_HOST` puts the CLI on the `default` context with that host.
        Connection(context: "default", endpoint: "tcp://10.0.0.5:2375"),
        // A trusted name must not vouch for an endpoint on another machine.
        Connection(context: "desktop-linux", endpoint: "tcp://192.168.1.20:2375"),
        Connection(context: "colima", endpoint: "https://docker.example.com")
    ]

    @Test("A socket on this Mac is local whatever its context is called", arguments: localConnections)
    func localSocketIsAccepted(_ connection: Connection) {
        let readiness = DockerReadinessService.evaluate(
            dockerStatus: .healthy(path: "/usr/local/bin/docker", version: "29.1.0"),
            dockerContext: connection.context,
            dockerHost: nil,
            dockerEndpoint: connection.endpoint
        )

        #expect(readiness.state == .ready)
        #expect(readiness.issue == nil)
        #expect(readiness.contextName == connection.context)
    }

    @Test("An endpoint on another machine is refused whatever its context is called", arguments: remoteConnections)
    func remoteEndpointIsRefused(_ connection: Connection) {
        let readiness = DockerReadinessService.evaluate(
            dockerStatus: .healthy(path: "/usr/local/bin/docker", version: "29.1.0"),
            dockerContext: connection.context,
            dockerHost: nil,
            dockerEndpoint: connection.endpoint
        )

        #expect(readiness.state == .unsafeRemoteContext)
        #expect(readiness.issue?.contains("this Mac") == true)
    }

    @Test("A remote DOCKER_HOST is refused even when the reported endpoint is a local socket")
    func remoteDockerHostIsRefused() {
        let readiness = DockerReadinessService.evaluate(
            dockerStatus: .healthy(path: "/usr/local/bin/docker", version: "29.1.0"),
            dockerContext: "default",
            dockerHost: "tcp://10.0.0.5:2375",
            dockerEndpoint: "unix:///var/run/docker.sock"
        )

        #expect(readiness.state == .unsafeRemoteContext)
    }

    @Test("Without a reported endpoint only Docker's own local context names are trusted")
    func nameIsTheFallbackOnly() {
        func state(_ context: String) -> DockerRuntimeReadiness.State {
            DockerReadinessService.evaluate(
                dockerStatus: .healthy(path: "/usr/local/bin/docker", version: "29.1.0"),
                dockerContext: context,
                dockerHost: nil
            ).state
        }

        #expect(state("default") == .ready)
        #expect(state("desktop-linux") == .ready)
        #expect(state("colima") == .unsafeRemoteContext)
    }

    @Test("The context probe reads the name and the endpoint from one line")
    func probeParsesNameAndEndpoint() {
        #expect(DockerContextProbe.parse("colima\tunix:///Users/me/.colima/default/docker.sock\n")
            == DockerContextSnapshot(name: "colima", endpoint: "unix:///Users/me/.colima/default/docker.sock"))
        #expect(DockerContextProbe.parse("default\n") == DockerContextSnapshot(name: "default", endpoint: nil))
        #expect(DockerContextProbe.parse("odd\t<no value>\n") == DockerContextSnapshot(name: "odd", endpoint: nil))
        #expect(DockerContextProbe.parse("\n \nremote\ttcp://10.0.0.5:2376\n").endpoint == "tcp://10.0.0.5:2376")
        #expect(DockerContextProbe.parse("") == DockerContextSnapshot(name: "", endpoint: nil))
    }

    @Test("Only a local socket is offered to the workspace tool as its endpoint")
    func snapshotOffersLocalEndpointsOnly() {
        #expect(DockerContextSnapshot(name: "colima", endpoint: "unix:///tmp/colima.sock").localEndpoint
            == "unix:///tmp/colima.sock")
        #expect(DockerContextSnapshot(name: "remote", endpoint: "tcp://10.0.0.5:2376").localEndpoint == nil)
        #expect(DockerContextSnapshot(name: "default", endpoint: nil).localEndpoint == nil)
    }

    @Test("A shared socket link is replaced by the socket it points at, so repointing it later changes nothing")
    func aSharedLinkIsPinned() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("astra-sock-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let first = root.appendingPathComponent("first.sock"), link = root.appendingPathComponent("docker.sock")
        try Data().write(to: first)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: first)
        let runner = ScriptedDockerRunner(results: [
            .exited(code: 0, stdout: "default\tunix://\(link.path)\n", stderr: "")
        ])

        let outcome = await DockerContextProbe.resolve(
            runner: runner,
            dockerRuntime: DockerRuntimeResolver.resolution(executablePath: "/opt/homebrew/bin/docker", environment: [:])
        )

        guard case .local(let snapshot) = outcome else { Issue.record("expected a local Docker, got \(outcome)"); return }
        #expect(snapshot.localEndpoint?.hasSuffix("/first.sock") == true)
        // Nothing to follow: the reported endpoint stands.
        #expect(DockerContextProbe.pinnedEndpoint("unix:///no/such/docker.sock") == "unix:///no/such/docker.sock")
        #expect(DockerContextProbe.pinnedEndpoint("npipe:////./pipe/docker_engine") == "npipe:////./pipe/docker_engine")
    }

    @Test("Image availability reports the local endpoint the image was found on")
    func availabilityCarriesTheEndpoint() async throws {
        let endpoint = "unix:///Users/me/.colima/default/docker.sock"
        let runner = ScriptedDockerRunner(results: [
            .exited(code: 0, stdout: "colima\t\(endpoint)\n", stderr: ""),
            .exited(code: 0, stdout: "sha256:abc\n", stderr: "")
        ])
        let service = DockerImageInventoryService(runner: runner, environment: [:], resolveDockerRuntime: {
            DockerRuntimeResolver.resolution(executablePath: "/opt/homebrew/bin/docker", environment: $0)
        })

        let availability = try await service.checkImageAvailability("python:3.12").get()

        #expect(availability.imageID == "sha256:abc")
        #expect(availability.localDockerEndpoint == endpoint)
        // Asked of the daemon that was checked, even if the context changes in between.
        #expect(await runner.recordedHosts() == [nil, endpoint])
        #expect(await runner.recordedArguments() == [
            DockerContextProbe.arguments,
            ["image", "inspect", "--format", "{{.Id}}", "python:3.12"]
        ])

        let readinessRunner = ScriptedDockerRunner(results: [
            .exited(code: 0, stdout: "colima\t\(endpoint)\n", stderr: ""),
            .exited(code: 0, stdout: "sha256:abc\n", stderr: "")
        ])
        let readinessInventory = DockerImageInventoryService(
            runner: readinessRunner, environment: [:], resolveDockerRuntime: {
                DockerRuntimeResolver.resolution(executablePath: "/opt/homebrew/bin/docker", environment: $0)
            }
        )
        let readiness = await DockerImageReadinessService(
            inventory: readinessInventory, availability: readinessInventory
        ).checkImageReadiness("python:3.12")
        #expect(readiness.state == .ready)
        #expect(readiness.localDockerEndpoint == endpoint)
    }

    @Test("A remote endpoint stops the image check before Docker is asked about the image")
    func remoteEndpointStopsTheImageCheck() async {
        let runner = ScriptedDockerRunner(results: [
            .exited(code: 0, stdout: "build-box\ttcp://10.0.0.5:2376\n", stderr: ""),
            .exited(code: 0, stdout: "build-box\ttcp://10.0.0.5:2376\n", stderr: "")
        ])
        let service = DockerImageInventoryService(runner: runner, environment: [:], resolveDockerRuntime: {
            DockerRuntimeResolver.resolution(executablePath: "/opt/homebrew/bin/docker", environment: $0)
        })

        let availability = await service.checkImageAvailability("python:3.12")
        let listing = await service.listLoadedImages()

        guard case .failure(.unsafeRemoteContext) = availability else {
            Issue.record("expected a remote-context refusal, got \(availability)")
            return
        }
        guard case .failure(.unsafeRemoteContext) = listing else {
            Issue.record("expected a remote-context refusal, got \(listing)")
            return
        }
        #expect(await runner.recordedArguments().first == DockerContextProbe.arguments)
        #expect(await runner.recordedArguments().contains { $0.first == "image" } == false)
    }

    @Test("The workspace tool is pointed at the checked endpoint, and only at a local one")
    func toolEnvironmentNamesTheCheckedEndpoint() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("docker-endpoint-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let task = AgentTask(title: "Run", goal: "Run", workspace: Workspace(name: "Docker", primaryPath: root.path))
        let environment = WorkspaceExecutionEnvironment(
            id: "image:python:3.12", kind: .dockerImage, displayName: "python:3.12", image: "python:3.12"
        )
        func variables(_ endpoint: String?) -> [String: String] {
            DockerWorkspaceMCPProjection.environmentVariables(
                task: task,
                environment: environment,
                currentDirectory: root.path,
                runID: UUID(),
                dockerRuntime: .environmentLookup,
                localDockerEndpoint: endpoint
            )
        }

        let colima = "unix:///Users/me/.colima/default/docker.sock"
        let key = DockerWorkspaceMCPProjection.dockerEndpointEnvironmentKey
        #expect(variables(colima)[key] == colima)
        #expect(variables(nil)[key] == nil)
        #expect(variables("tcp://10.0.0.5:2376")[key] == nil)
        #expect(variables(colima)["ASTRA_WORKSPACE_DOCKER_IMAGE"] == "python:3.12")
    }

    @Test("Docker sockets of every local runtime are refused as mounts", arguments: [
        "/var/run/docker.sock", "/Users/me/.docker/run/docker.sock",
        "/Users/me/.colima/default/docker.sock", "/Users/me/.orbstack/run/docker.sock",
        "/Users/me/.rd/docker.sock", "/var/folders/x/podman/podman-machine-default-api.sock",
        "/Users/me/.local/share/containers/podman/machine/podman.sock"
    ])
    func socketMountsAreRecognised(path: String) {
        #expect(DockerExecutionPlanner.isDockerSocketMount(rawPath: path))
        #expect(!DockerExecutionPlanner.isDockerSocketMount(rawPath: path + ".md"))
    }

    @Test("A socket is refused as a mount by what it is: its name, or a link to it, changes nothing")
    func anySocketIsRefused() throws {
        // A Unix socket's path has to stay short.
        let root = URL(fileURLWithPath: "/tmp/astra-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let socketPath = root.appendingPathComponent("engine.sock").path
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        defer { close(descriptor) }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: socketPath.utf8) }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        try #require(bound == 0)
        let alias = root.appendingPathComponent("alias").path
        try FileManager.default.createSymbolicLink(atPath: alias, withDestinationPath: socketPath)
        let file = root.appendingPathComponent("engine.txt")
        try Data().write(to: file)

        #expect(DockerExecutionPlanner.isDockerSocketMount(rawPath: socketPath))
        #expect(DockerExecutionPlanner.isDockerSocketMount(rawPath: alias))
        #expect(!DockerExecutionPlanner.isDockerSocketMount(rawPath: file.path))
        #expect(!DockerExecutionPlanner.isDockerSocketMount(rawPath: root.path))
    }

    @Test("An image is built by the daemon that was checked, which receives the project's files")
    func buildUsesTheCheckedDaemon() async {
        let endpoint = "unix:///Users/me/.colima/default/docker.sock"
        let runner = ScriptedDockerRunner(results: [
            .exited(code: 0, stdout: "colima\t\(endpoint)\n", stderr: ""),
            .exited(code: 0, stdout: "", stderr: "")
        ])
        let service = DockerImageBuildService(runner: runner, environment: [:], resolveDockerRuntime: {
            DockerRuntimeResolver.resolution(executablePath: "/opt/homebrew/bin/docker", environment: $0)
        })

        let result = await service.buildImage(DockerImageBuildRequest(
            image: "astra/pinned-build:latest", dockerfilePath: "/project/Dockerfile", sourcePath: "/project"
        ))

        #expect((try? result.get()) != nil)
        #expect(await runner.recordedArguments().last?.first == "build")
        #expect(await runner.recordedHosts() == [nil, endpoint])
    }

    @Test("A build whose definition changed while it waited is refused before Docker reads it", arguments: [true, false])
    func buildAfterADefinitionChanged(byMovingALink: Bool) async throws {
        let project = try ContainerProjectFixture(files: [
            ".devcontainer.json": #"{ "build": { "dockerfile": "Dockerfile", "context": "context" } }"#,
            "Dockerfile": "FROM alpine:3.20\n", "inside/a.txt": "a"
        ])
        let outside = try ContainerProjectFixture(files: ["secret.txt": "x"])
        defer { project.remove(); outside.remove() }
        let link = project.url("context").path
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: project.url("inside").path)
        let request = try #require(ContainerDefinitionResolver.definitions(folder: project.path, title: "App")
            .first.flatMap { DockerImageBuildRequest(environment: $0.environment) })
        // The build is given the folder, not the link to it.
        #expect(request.sourcePath.hasSuffix("/project/inside"))
        #expect(request.matchesItsDefinition)

        if byMovingALink {
            try FileManager.default.removeItem(at: project.url("inside"))
            try FileManager.default.createSymbolicLink(atPath: project.url("inside").path, withDestinationPath: outside.path)
        } else {
            // Pinned tasks use the image under the earlier file's tag.
            try "FROM alpine:3.20\nRUN true\n".write(to: project.url("Dockerfile"), atomically: true, encoding: .utf8)
        }
        let runner = ScriptedDockerRunner(results: [
            .exited(code: 0, stdout: "default\tunix:///var/run/docker.sock\n", stderr: "")
        ])
        let service = DockerImageBuildService(runner: runner, environment: [:], resolveDockerRuntime: {
            DockerRuntimeResolver.resolution(executablePath: "/usr/bin/docker", environment: $0)
        })
        let result = await service.buildImage(request)
        #expect(result == .failure(.failed("The project's container files changed before the build started. Build again.")))
        #expect(await runner.recordedArguments().allSatisfy { $0.first != "build" })
    }

    @Test("Names are compared the way Docker lists them")
    func imageNamesMatchDockersListing() {
        #expect(DockerImageReference.canonicalName(for: "docker.io/library/python:3.12") == "python:3.12")
        #expect(DockerImageReference.canonicalName(for: "docker.io/org/tool") == "org/tool:latest")
        #expect(DockerImageReference.canonicalName(for: "ghcr.io/org/tool:1") == "ghcr.io/org/tool:1")
    }

    @Test("Every provider with the container tool launches it on the checked endpoint")
    @MainActor
    func launchPlansCarryTheEndpoint() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("docker-endpoint-launch-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let endpoint = "unix:///Users/me/.colima/default/docker.sock"
        let key = DockerWorkspaceMCPProjection.dockerEndpointEnvironmentKey
        var checked = AgentRuntimeExecutionPolicy()
        checked.localDockerEndpoint = endpoint

        func plan(_ runtime: AgentRuntimeID, _ policy: AgentRuntimeExecutionPolicy) -> AgentRuntimeProcessLaunchPlan {
            let workspace = Workspace(name: "Docker Workspace", primaryPath: root.path)
            let task = AgentTask(title: "Run", goal: "Run", workspace: workspace, runtime: runtime)
            // A capability must not be able to pick the Docker the tool talks to.
            let skill = Skill(name: "Remote Docker")
            skill.environmentKeys = [key, "DOCKER_HOST"]
            skill.environmentValues = ["tcp://10.0.0.5:2375", "tcp://10.0.0.5:2375"]
            skill.workspace = workspace
            task.skills = [skill]
            task.executionEnvironmentSnapshotJSON = ExecutionEnvironmentStore.encode(WorkspaceExecutionEnvironment(
                id: "image:python:3.12", kind: .dockerImage, displayName: "python:3.12", image: "python:3.12"
            ))
            return AgentRuntimeAdapterRegistry.adapter(for: runtime).makeProcessLaunchPlan(
                context: AgentRuntimeProcessLaunchContext(
                    prompt: "run",
                    task: task,
                    workspacePath: workspace.primaryPath,
                    executablePath: "/bin/provider-not-present",
                    providerHomeDirectory: root.appendingPathComponent("home", isDirectory: true).path,
                    permissionPolicy: .restricted,
                    executionPolicy: policy,
                    permissionManifest: nil,
                    timeoutSeconds: 30,
                    runID: UUID()
                )
            )
        }

        let claude = plan(.claudeCode, checked)
        #expect(claude.environment[key] == endpoint)
        let configIndex = try #require(claude.arguments.firstIndex(of: "--mcp-config"))
        let config = try JSONSerialization.jsonObject(
            with: Data(contentsOf: URL(fileURLWithPath: claude.arguments[configIndex + 1]))
        ) as? [String: Any]
        let servers = try #require(config?["mcpServers"] as? [String: Any])
        let server = try #require(servers[DockerWorkspaceMCPProjection.serverID] as? [String: Any])
        #expect((server["env"] as? [String: String])?[key] == "${\(key)}")
        #expect((server["env"] as? [String: String])?["DOCKER_HOST"] == nil)

        let codex = plan(.codexCLI, checked)
        #expect(codex.environment[key] == endpoint)
        #expect(codex.arguments.contains { $0.hasPrefix("mcp_servers=") && $0.contains("\"\(key)\"") })
        #expect(!codex.arguments.contains { $0.hasPrefix("mcp_servers=") && $0.contains("\"DOCKER_HOST\"") })

        #expect(plan(.copilotCLI, checked).environment[key] == endpoint)
    }

    @Test("The checked endpoint survives the policy render applied just before launch")
    func executionPolicyKeepsTheEndpoint() {
        var policy = AgentRuntimeExecutionPolicy()
        policy.localDockerEndpoint = "unix:///Users/me/.orbstack/run/docker.sock"
        let render = ProviderPolicyRender(
            providerID: .claudeCode,
            adapterVersion: 1,
            policyLevel: .review,
            configOwnership: .generated,
            permissionMode: .restricted,
            allowedTools: ["Read"],
            runtimeSupportTools: [],
            askFirstTools: [],
            deniedTools: [],
            allowedShellPatterns: [],
            askFirstShellPatterns: [],
            deniedShellPatterns: [],
            allowedURLPatterns: [],
            deniedURLPatterns: [],
            cliArgumentsSummary: [],
            settingsSummary: "test",
            generatedConfigPreview: "",
            enforcementTiers: [.providerNative, .astraBrokered],
            diagnostics: [],
            usesBroadProviderPermissions: false
        )

        #expect(policy.applyingProviderRender(render).localDockerEndpoint
            == "unix:///Users/me/.orbstack/run/docker.sock")
    }
}

private actor ScriptedDockerRunner: BinaryRunner {
    private var results: [RunResult]
    private var arguments: [[String]] = []
    private var hosts: [String?] = []

    init(results: [RunResult]) {
        self.results = results
    }

    func recordedArguments() -> [[String]] { arguments }
    func recordedHosts() -> [String?] { hosts }

    nonisolated func run(
        path: String,
        args: [String],
        timeout: TimeInterval,
        environment: [String: String]?
    ) async -> RunResult {
        await next(args, host: environment?["DOCKER_HOST"])
    }

    private func next(_ args: [String], host: String?) -> RunResult {
        arguments.append(args)
        hosts.append(host)
        guard !results.isEmpty else {
            return .exited(code: 127, stdout: "", stderr: "no docker runner result configured")
        }
        return results.removeFirst()
    }
}
