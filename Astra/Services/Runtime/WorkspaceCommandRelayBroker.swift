import Foundation
import ASTRACore
import ASTRAModels
import WorkspaceToolSupport

/// Runs the `astra-workspace` commands of one run whose provider takes no MCP
/// server. The provider's shell leaves a request in a folder made for this
/// run, and ASTRA runs it in the task's container with the tool's own
/// executor, so a provider whose sandbox refuses Docker works like any other.
final class WorkspaceCommandRelayBroker: Equatable, @unchecked Sendable {
    let directory: String
    let nonce: String
    private let listener: HostControlBrokerDropListener

    /// Nil when the folder could not be made. Only ASTRA's own helper, started
    /// below `ancestor`, is answered.
    init?(
        configuration: WorkspaceToolConfiguration,
        helperPath: String = DockerWorkspaceMCPProjection.astraWorkspaceToolPath(),
        ancestor: Int32 = getpid()
    ) {
        let nonce = HostControlBrokerFileDrop.newToken()
        let listener = HostControlBrokerDropListener(
            token: nonce,
            authorize: { RemoteWorkspaceJobOwnerBinding.helper($0, isExecutable: helperPath, startedBy: ancestor) },
            handle: { WorkspaceCommandRelay.answer($0, configuration: configuration) }
        )
        guard let directory = listener.start(candidateDirectory: "/tmp/astra-workspace-" + UUID().uuidString) else { return nil }
        self.directory = directory
        self.nonce = nonce
        self.listener = listener
    }

    deinit { listener.invalidate() }

    func stop() { listener.invalidate() }

    static func == (one: WorkspaceCommandRelayBroker, other: WorkspaceCommandRelayBroker) -> Bool { one === other }

    /// What the provider's shell needs to reach this run's folder.
    func environment(addedTo base: [String: String], toolsPath: String = RuntimePathResolver.astraToolsPath) -> [String: String] {
        var environment = base
        environment[WorkspaceCommandRelay.directoryKey] = directory
        environment[WorkspaceCommandRelay.nonceKey] = nonce
        let path = (base["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin").split(separator: ":").map(String.init)
        environment["PATH"] = ([toolsPath] + path.filter { $0 != toolsPath }).joined(separator: ":")
        return environment
    }
}

extension AgentRuntimeProcessLaunchPlan {
    /// This run's container commands go through its provider's own shell.
    var usesWorkspaceCommandRelay: Bool {
        commandPlannedFields["shell_route"] == DockerWorkspaceShellRoute.commandLineRecord
    }

    /// The plan with its command relay open. Nil when it could not be opened.
    @MainActor
    func openingWorkspaceCommandRelay(
        task: AgentTask, runID: UUID?, dockerRuntime: DockerRuntimeResolution, localDockerEndpoint: String?
    ) -> AgentRuntimeProcessLaunchPlan? {
        // The mounts the container has are the ones this plan resolved.
        let variables = DockerWorkspaceMCPProjection.environmentVariables(
            task: task, environment: executionEnvironment, currentDirectory: currentDirectory, runID: runID,
            dockerRuntime: dockerRuntime, localDockerEndpoint: localDockerEndpoint
        ).merging(["ASTRA_WORKSPACE_DOCKER_MOUNTS": DockerWorkspaceMCPProjection.mountsJSON(executionEnvironment.mounts)]) { $1 }
        guard let configuration = try? WorkspaceToolConfiguration.fromEnvironment(variables),
              let relay = WorkspaceCommandRelayBroker(configuration: configuration) else { return nil }
        var plan = self
        plan.environment = relay.environment(addedTo: environment)
        plan.workspaceCommandRelay = relay
        if let runID { WorkspaceContainerToolList.read(for: runID, configuration: configuration) }
        return plan
    }
}

extension AgentRuntimeProcessRunner {
    /// The last step before the provider starts: its container is ready, and
    /// so is its way in.
    @MainActor
    func planWithWorkspaceRoute(
        _ plan: AgentRuntimeProcessLaunchPlan, context: AgentRuntimeProcessLaunchContext
    ) async -> SandboxedPlanOutcome {
        guard plan.usesWorkspaceCommandRelay else { return .plan(plan) }
        let endpoint = context.executionPolicy.localDockerEndpoint
        if let ready = plan.openingWorkspaceCommandRelay(
            task: context.task, runID: context.runID,
            dockerRuntime: dockerRuntimeProvider() ?? .environmentLookup, localDockerEndpoint: endpoint
        ) { return .plan(ready) }
        let message = "ASTRA could not open this run's way into the project's container. Restart ASTRA and send the message again."
        AppLogger.audit(.workerBlocked, category: "Worker", taskID: context.taskSnapshot.id, fields: [
            "runtime": plan.runtime.rawValue, "reason": "workspace_command_relay_unavailable"
        ], level: .error)
        return .blocked(await endingUnusedWorkspaceContainer(
            AgentProcessResult(
                exitCode: -1, error: message,
                runtimeStopReason: "workspace_command_relay_unavailable", runtimeStopMessage: message
            ), plan: plan, taskID: context.taskSnapshot.id, localEndpoint: endpoint
        ))
    }
}
