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
            let result = await runner.run(
                path: dockerRuntime.executablePath,
                args: Self.arguments(containerName: containerName),
                timeout: Self.timeout,
                environment: launchEnvironment
            )
            // The services a Compose project runs beside it stop with it.
            await WorkspaceContainerCompanions.stop(of: containerName) { arguments, timeout in
                await runner.run(path: dockerRuntime.executablePath, args: arguments, timeout: timeout, environment: launchEnvironment)
            }
            return result
        }.value
        if result.isSuccess { return .stopped }
        if case .exited = result.outcome, result.stderr.lowercased().contains("no such container") { return .notRunning }
        return .unconfirmed
    }
}

extension AgentRuntimeProcessRunner {
    /// Stops the container the proof names and records Docker's answer in it,
    /// so that the receipt can end the run's reservation. No answer changes
    /// nothing: the reservation then holds the container as unconfirmed.
    /// A relay command in a stopped container ends at once; a job's start
    /// can still be writing its record.
    static let relayDrainSeconds: Double = 20

    func endingWorkspaceContainer(_ result: AgentProcessResult, taskID: UUID, localEndpoint: String?) async -> AgentProcessResult {
        guard var proof = result.executionStopProof, let name = proof.container?.name,
              let dockerRuntime = dockerRuntimeProvider(), !dockerRuntime.usesEnvironmentLookup else { return result }
        func stop() async -> DockerWorkspaceContainerStop.Outcome {
            await DockerWorkspaceContainerStop()
                .stop(containerName: name, dockerRuntime: dockerRuntime, localEndpoint: localEndpoint)
        }
        // The relay's commands run from ASTRA and can outlast the provider
        // too: none starts after this, and the stop counts once they ended.
        let relays = WorkspaceCommandRelayGate.closing(container: name)
        var outcome = await stop()
        // The tool can outlast the provider, and one that still has a command
        // to run would start the container again. So Docker's answer counts
        // only when it comes after a look at this Mac that finds nothing left.
        if let earlier = proof.localSurvivors, !earlier.clean {
            let current = await Task.detached { RuntimeExecutionLocalSurvivors.observeSettled(earlier.launch, polls: 40) }.value
            proof = proof.observing(current)
            outcome = current.clean ? await stop() : .unconfirmed
        }
        if !relays.isEmpty, outcome != .unconfirmed {
            outcome = await WorkspaceCommandRelayGate.drained(relays, within: Self.relayDrainSeconds) ? await stop() : .unconfirmed
        }
        AppLogger.audit(.runtimeStreamDebug, category: "Worker", taskID: taskID, fields: [
            "event": "workspace_container_stop", "result": outcome.rawValue, "container_name": name
        ], level: outcome == .unconfirmed ? .warning : .debug)
        // "Not there" from a daemon other than the one the launch used says nothing.
        if outcome != .unconfirmed, let localEndpoint, DockerContextProbe.isLocalEndpoint(localEndpoint) {
            proof = proof.endingContainer(at: Date())
        }
        var ended = result
        ended.executionStopProof = proof
        return ended
    }
}
