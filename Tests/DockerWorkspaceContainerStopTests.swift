import Foundation
import Testing
import ASTRAModels
import ASTRACore
@testable import ASTRA

/// A task's container is made before its provider starts and serves the next
/// run too. ASTRA stops it after the provider ends.
@Suite("Workspace container stop", .serialized)
@MainActor
struct DockerWorkspaceContainerStopTests {
    /// A `docker` that writes what it was asked, and through which daemon.
    private struct FakeDocker {
        let root: URL
        var docker: URL { root.appendingPathComponent("docker") }
        var log: URL { root.appendingPathComponent("log") }

        init(stop: String = "exit 0") throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent("astra-container-stop-\(UUID())")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let script = """
            #!/bin/sh
            printf '%s|%s|%s\\n' "$*" "$DOCKER_HOST" "${DOCKER_CONTEXT-unset}" >> '\(log.path)'
            case "$1 $2" in
              stop*) \(stop) ;;
              "image inspect") echo '{"Id":"sha256:test","Config":{}}' ;;
              "container inspect") echo 'Error: No such container' >&2; exit 1 ;;
              *) exit 0 ;;
            esac
            """
            try script.write(to: docker, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: docker.path)
        }

        var runtime: DockerRuntimeResolution {
            DockerRuntimeResolver.resolution(executablePath: docker.path, environment: ["PATH": "/usr/bin:/bin"])
        }

        func calls() -> [String] {
            ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
        }

        /// The stops, apart from what prepares the container before the run.
        func lines() -> [String] { calls().filter { $0.hasPrefix("stop") } }

        func remove() { try? FileManager.default.removeItem(at: root) }
    }

    private nonisolated static let container = WorkspaceExecutionEnvironment(
        id: "image:test", kind: .dockerImage, displayName: "Test", image: "test:1"
    )

    private func runProvider(
        _ docker: FakeDocker,
        executable: String = "/usr/bin/true",
        environment: WorkspaceExecutionEnvironment = container,
        runID: UUID = UUID(),
        localEndpoint: String? = "unix:///tmp/checked.sock"
    ) async -> (task: AgentTask, result: AgentProcessResult) {
        let plan = AgentRuntimeProcessLaunchPlan(
            runtime: .claudeCode, executablePath: executable, arguments: [],
            currentDirectory: docker.root.path, environment: [:], browserShimDirectory: nil,
            providerVersion: nil, parsesJSONLines: false, executionEnvironment: environment
        )
        let task = AgentTask(title: "Container stop", goal: "Synthetic")
        var policy = AgentRuntimeExecutionPolicy.default
        policy.localDockerEndpoint = localEndpoint
        let runtime = docker.runtime
        let runner = AgentRuntimeProcessRunner(
            sandboxSettingsProvider: { _ in ExecutionSandboxSettings(enforcement: .off) },
            dockerRuntimeProvider: { runtime }
        )
        let result = await runner.runRuntimeProcess(
            adapter: StopFixtureAdapter(plan: plan), prompt: "Synthetic", task: task,
            workspacePath: docker.root.path, executablePath: executable, homeDirectory: docker.root.path,
            permissionPolicy: .restricted, executionPolicy: policy, timeoutSeconds: 20, runID: runID,
            onLine: { _, _ in }
        )
        return (task, result)
    }

    @Test("A finished container run stops its own container, on the daemon the launch checked")
    func finishedRunStopsItsContainer() async throws {
        let docker = try FakeDocker()
        defer { docker.remove() }
        let runID = UUID()

        let (task, result) = await runProvider(docker, runID: runID)

        #expect(result.exitCode == 0)
        let name = DockerWorkspaceMCPProjection.containerName(taskID: task.id)
        #expect(docker.lines() == ["stop --time 5 \(name)|unix:///tmp/checked.sock|"])
        #expect(result.executionStopProof?.container?.name == name)
        #expect(result.executionStopProof?.containerEnded == true)
    }

    @Test("The container is ready before the provider starts, and one that cannot be made blocks the run")
    func containerComesFirst() async throws {
        let docker = try FakeDocker()
        defer { docker.remove() }
        let (_, result) = await runProvider(docker)
        #expect(result.exitCode == 0)
        let calls = docker.calls().map { String($0.prefix { $0 != " " && $0 != "|" }) }
        // The `exec` marks the container as made completely. After the stop,
        // the network of a Compose project's services is given back; this task has none.
        #expect(calls == ["image", "container", "run", "create", "start", "exec", "stop", "network"])

        let refusing = try FakeDocker()
        defer { refusing.remove() }
        let script = try String(contentsOf: refusing.docker, encoding: .utf8)
        try script.replacingOccurrences(of: "  *) exit 0", with: "  run*) echo 'exec: \"sh\": executable file not found' >&2; exit 127 ;;\n  *) exit 0")
            .write(to: refusing.docker, atomically: false, encoding: .utf8)
        let marker = refusing.root.appendingPathComponent("ran")
        let provider = refusing.root.appendingPathComponent("provider")
        try "#!/bin/sh\ntouch '\(marker.path)'\n".write(to: provider, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: provider.path)
        let (_, blocked) = await runProvider(refusing, executable: provider.path)
        #expect(blocked.runtimeStopReason == "docker_image_without_shell")
        #expect(blocked.error?.contains("no shell") == true)
        #expect(!FileManager.default.fileExists(atPath: marker.path))
    }

    @Test("No answer from Docker, or one from an unchecked daemon, leaves the container unconfirmed",
          arguments: ["echo 'Cannot connect to the Docker daemon' >&2; exit 1", "exit 0"])
    func unansweredStopIsRecorded(stop: String) async throws {
        let docker = try FakeDocker(stop: stop)
        defer { docker.remove() }

        let (_, result) = await runProvider(docker, localEndpoint: stop == "exit 0" ? nil : "unix:///tmp/checked.sock")

        #expect(docker.lines().count == 1)
        let proof = try #require(result.executionStopProof)
        #expect(proof.container != nil && !proof.containerEnded && !proof.permitsReplacement)
    }

    @Test("While a helper of the run is alive Docker's answer does not count; once it is gone Docker is asked again")
    func lingeringHelperKeepsTheContainerUnconfirmed() async throws {
        let docker = try FakeDocker()
        defer { docker.remove() }
        let process = try await RuntimeRecoveryLocalSurvivorTests.finished("/usr/bin/perl", ["-e", RuntimeRecoveryLocalSurvivorTests.daemon])
        let proof = try #require(process.stopProof(executionID: UUID(), toolsStopped: false, remoteWorkExcluded: true,
            observingLocalSurvivors: true, containerName: "astra-x"))
        let survivors = try #require(proof.localSurvivors?.survivors)
        #expect(!survivors.isEmpty)
        let runtime = docker.runtime
        let runner = AgentRuntimeProcessRunner(dockerRuntimeProvider: { runtime })
        var result = AgentProcessResult(exitCode: 0)
        result.executionStopProof = proof

        let held = await runner.endingWorkspaceContainer(result, taskID: UUID(), localEndpoint: "unix:///tmp/checked.sock")
        #expect(held.executionStopProof?.containerEnded == false)
        #expect(docker.lines().count == 1)

        try await RuntimeRecoveryLocalSurvivorTests.stop(survivors)
        let ended = await runner.endingWorkspaceContainer(result, taskID: UUID(), localEndpoint: "unix:///tmp/checked.sock")
        #expect(ended.executionStopProof?.permitsReplacement == true)
        #expect(docker.lines().count == 3)
    }

    @Test("A host run asks Docker nothing")
    func hostRunAsksNothing() async throws {
        let docker = try FakeDocker()
        defer { docker.remove() }

        let (_, result) = await runProvider(docker, environment: .host)

        #expect(docker.calls().isEmpty)
        #expect(result.executionStopProof != nil && result.executionStopProof?.container == nil)
    }

    @Test("A provider that never launched leaves no container running")
    func failedLaunchStopsTheContainer() async throws {
        let docker = try FakeDocker()
        defer { docker.remove() }

        let (_, result) = await runProvider(docker, executable: "/nonexistent/provider")

        #expect(result.exitCode != 0)
        #expect(docker.calls().contains { $0.hasPrefix("start ") })
        #expect(docker.lines().count == 1)
    }

    @Test("Only Docker's own answer counts as stopped or not running")
    func outcomes() async throws {
        let cases: [(String, DockerWorkspaceContainerStop.Outcome)] = [
            ("exit 0", .stopped),
            ("echo 'Error response from daemon: No such container: astra-x' >&2; exit 1", .notRunning),
            ("echo 'Cannot connect to the Docker daemon' >&2; exit 1", .unconfirmed)
        ]
        for (script, expected) in cases {
            let docker = try FakeDocker(stop: script)
            defer { docker.remove() }
            let outcome = await DockerWorkspaceContainerStop()
                .stop(containerName: "astra-x", dockerRuntime: docker.runtime, localEndpoint: nil)
            #expect(outcome == expected)
        }
    }

    @Test("A cancelled run still stops its container")
    func cancelledRunStillStops() async throws {
        let docker = try FakeDocker()
        defer { docker.remove() }
        let runtime = docker.runtime

        let outcome = await Task { () -> DockerWorkspaceContainerStop.Outcome in
            withUnsafeCurrentTask { $0?.cancel() }
            return await DockerWorkspaceContainerStop()
                .stop(containerName: "astra-x", dockerRuntime: runtime, localEndpoint: nil)
        }.value

        #expect(outcome == .stopped)
        #expect(docker.lines().count == 1)
    }

    @Test("A remote endpoint is never used")
    func remoteEndpointIsIgnored() async throws {
        let docker = try FakeDocker()
        defer { docker.remove() }

        _ = await DockerWorkspaceContainerStop()
            .stop(containerName: "astra-x", dockerRuntime: docker.runtime, localEndpoint: "tcp://192.0.2.1:2375")

        #expect(docker.lines().allSatisfy { !$0.contains("192.0.2.1") })
    }
}

private struct StopFixtureAdapter: AgentRuntimeProcessLaunchPlanning, AgentRuntimeProcessEventParsing {
    let plan: AgentRuntimeProcessLaunchPlan
    var id: AgentRuntimeID { .claudeCode }
    let descriptor = AgentRuntimeDescriptor(
        id: .claudeCode, displayName: "Fixture", executableName: "fixture", installHint: "", authHint: "",
        defaultModels: ["fixture"], supportsAstraRunProtocol: false
    )
    let providerRuntimeMessages = ProviderRuntimeMessages.claudeCode
    func makeProcessLaunchPlan(context: AgentRuntimeProcessLaunchContext) -> AgentRuntimeProcessLaunchPlan { plan }
    func parseProcessEvents(line: String, parsesJSONLines: Bool) -> [ParsedEvent] { [] }
    func blockingProcessPermissionMessage(line: String, parsesJSONLines: Bool) -> String? { nil }
}
