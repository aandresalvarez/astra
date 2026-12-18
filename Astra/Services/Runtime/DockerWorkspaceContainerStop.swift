import Foundation
import ASTRACore

/// Stops the container a run's project commands used, once the provider ended.
///
/// The workspace tool stops its own container when its input closes, but it is
/// the provider's child: Copilot signals it and kills it within a tenth of a
/// second, before any `docker stop` can finish. ASTRA outlives the provider and
/// knows the container's name, so the run does not depend on how its provider
/// treats its tools.
struct DockerWorkspaceContainerStop: Sendable {
    /// Time a command still running in the container gets to end by itself.
    static let graceSeconds = 5
    static let timeout: TimeInterval = 20

    var runner: any BinaryRunner = ProcessBinaryRunner()

    enum Outcome: String, Equatable, Sendable {
        case stopped
        /// The usual case: the tool stopped it, or no command ever started it.
        case notRunning = "not_running"
        /// Docker did not confirm it. The container may still be there.
        case unconfirmed
    }

    static func arguments(containerName: String) -> [String] {
        ["stop", "--time", String(graceSeconds), containerName]
    }

    func stop(containerName: String, dockerRuntime: DockerRuntimeResolution, localEndpoint: String?) async -> Outcome {
        var environment = dockerRuntime.environment
        if let localEndpoint, DockerContextProbe.isLocalEndpoint(localEndpoint) {
            // The daemon the launch check found, not whichever is current now.
            environment["DOCKER_HOST"] = localEndpoint
            environment["DOCKER_CONTEXT"] = ""
        }
        let runner = runner
        let launchEnvironment = environment
        // A cancelled run still has a container to stop, so this does not
        // inherit the run's cancellation.
        let result = await Task.detached {
            await runner.run(
                path: dockerRuntime.executablePath,
                args: Self.arguments(containerName: containerName),
                timeout: Self.timeout,
                environment: launchEnvironment
            )
        }.value
        if result.isSuccess { return .stopped }
        if case .exited = result.outcome, result.stderr.lowercased().contains("no such container") { return .notRunning }
        return .unconfirmed
    }
}

extension AgentRuntimeProcessRunner {
    func stopWorkspaceContainer(
        environment: WorkspaceExecutionEnvironment,
        taskID: UUID,
        runID: UUID?,
        localEndpoint: String?,
        dockerRuntime: DockerRuntimeResolution?
    ) async {
        guard DockerWorkspaceMCPProjection.isEnabled(for: environment),
              let dockerRuntime, !dockerRuntime.usesEnvironmentLookup else { return }
        let name = DockerWorkspaceMCPProjection.containerName(taskID: taskID, runID: runID)
        let outcome = await DockerWorkspaceContainerStop()
            .stop(containerName: name, dockerRuntime: dockerRuntime, localEndpoint: localEndpoint)
        AppLogger.audit(.runtimeStreamDebug, category: "Worker", taskID: taskID, fields: [
            "event": "workspace_container_stop", "result": outcome.rawValue, "container_name": name
        ], level: outcome == .unconfirmed ? .warning : .debug)
    }
}
