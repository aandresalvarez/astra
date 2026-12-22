import Darwin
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
    let configuration: WorkspaceToolConfiguration
    private let listener: HostControlBrokerDropListener
    private let gate: WorkspaceCommandRelayGate

    private let provider: WorkspaceCommandRelayProvider

    /// Nil when the folder could not be made. Only ASTRA's own helper, started
    /// below `provider` and holding open the request it names itself in, is
    /// answered: another run's provider that learned this folder and its nonce
    /// is then refused, even naming this run's helper. A run's provider is registered
    /// once it started; tests name one in advance with `provider`.
    init?(
        configuration: WorkspaceToolConfiguration,
        helperPath: String = DockerWorkspaceMCPProjection.astraWorkspaceToolPath(),
        provider providerProcessID: Int32? = nil
    ) {
        let nonce = HostControlBrokerFileDrop.newToken()
        let gate = WorkspaceCommandRelayGate(container: configuration.containerName)
        let provider = WorkspaceCommandRelayProvider(fixed: providerProcessID)
        let listener = HostControlBrokerDropListener(
            token: nonce,
            authorizeWriter: { caller, file in
                guard let ancestor = provider.processID() else { return false }
                return RemoteWorkspaceJobOwnerBinding.helper(caller, isExecutable: helperPath, startedBy: ancestor)
                    && WorkspaceCommandRelayWriter.process(caller, holds: file)
            },
            handle: { line in
                gate.admitting { WorkspaceCommandRelay.answer(line, configuration: configuration) }
                    ?? WorkspaceCommandRelay.closedAnswer
            }
        )
        guard let directory = listener.start(candidateDirectory: "/tmp/astra-workspace-" + UUID().uuidString) else { return nil }
        self.directory = directory
        self.nonce = nonce
        self.configuration = configuration
        self.listener = listener
        self.provider = provider
        self.gate = gate
        WorkspaceCommandRelayGate.register(gate)
    }

    deinit { stop() }

    func registerProviderProcess(_ processID: Int32) { provider.register(processID) }

    /// Takes no new command. One already running finishes on its own; the
    /// container's stop waits for it (`WorkspaceCommandRelayGate.closing`).
    func stop() {
        gate.close()
        listener.invalidate()
    }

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

/// Who wrote a request. The request names its writer, so the kernel is asked
/// whether that process holds the very file read: the helper keeps it open
/// until its answer comes, and a request written by anyone else is not open in
/// the process it names.
enum WorkspaceCommandRelayWriter {
    static func process(_ processID: Int32, holds file: HostControlBrokerFileDrop.RequestFile) -> Bool {
        let bytes = proc_pidinfo(processID, PROC_PIDLISTFDS, 0, nil, 0)
        guard bytes > 0 else { return false }
        let stride = MemoryLayout<proc_fdinfo>.stride
        var descriptors = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(bytes) / stride + 8)
        let filled = descriptors.withUnsafeMutableBytes {
            proc_pidinfo(processID, PROC_PIDLISTFDS, 0, $0.baseAddress, Int32($0.count))
        }
        guard filled > 0 else { return false }
        let size = Int32(MemoryLayout<vnode_fdinfo>.size)
        for entry in descriptors.prefix(Int(filled) / stride) where entry.proc_fdtype == UInt32(PROX_FDTYPE_VNODE) {
            var info = vnode_fdinfo()
            guard proc_pidfdinfo(processID, entry.proc_fd, PROC_PIDFDVNODEINFO, &info, size) == size else { continue }
            if info.pvi.vi_stat.vst_dev == file.device, info.pvi.vi_stat.vst_ino == file.inode { return true }
        }
        return false
    }
}

/// The provider process a relay answers for, known once it started.
final class WorkspaceCommandRelayProvider: @unchecked Sendable {
    private let condition = NSCondition()
    private var known: Int32?
    private let isFixed: Bool

    init(fixed processID: Int32?) { known = processID; isFixed = processID != nil }

    func register(_ processID: Int32) {
        guard !isFixed else { return }
        condition.lock(); known = processID; condition.broadcast(); condition.unlock()
    }

    /// Waits a moment for a provider that is still starting, as the
    /// host-control broker does.
    func processID(waiting seconds: TimeInterval = 2) -> Int32? {
        condition.lock(); defer { condition.unlock() }
        if known == nil { _ = condition.wait(until: Date().addingTimeInterval(seconds)) }
        return known
    }
}

/// Which relay commands are running for a container. A run's relay answers
/// from ASTRA, outside the provider's processes, so the provider's end does
/// not end them: the container's stop closes the relay first and waits for
/// them, and a command a closed relay was handed runs nothing.
final class WorkspaceCommandRelayGate: @unchecked Sendable {
    let container: String
    private let lock = NSLock()
    private var closed = false
    private var running = 0

    private static let registryLock = NSLock()
    nonisolated(unsafe) private static var open: [ObjectIdentifier: WorkspaceCommandRelayGate] = [:]

    init(container: String) { self.container = container }

    static func register(_ gate: WorkspaceCommandRelayGate) {
        registryLock.lock(); defer { registryLock.unlock() }
        open[ObjectIdentifier(gate)] = gate
    }

    /// Runs `work` unless the relay is closed.
    func admitting<T>(_ work: () -> T) -> T? {
        lock.lock()
        guard !closed else { lock.unlock(); return nil }
        running += 1
        lock.unlock()
        defer { lock.lock(); running -= 1; lock.unlock() }
        return work()
    }

    func close() {
        lock.lock(); closed = true; lock.unlock()
        Self.registryLock.lock(); Self.open[ObjectIdentifier(self)] = nil; Self.registryLock.unlock()
    }

    var isBusy: Bool { lock.lock(); defer { lock.unlock() }; return running > 0 }

    /// Closes every relay of the container and returns those that still run
    /// a command.
    static func closing(container: String) -> [WorkspaceCommandRelayGate] {
        registryLock.lock()
        let gates = open.values.filter { $0.container == container }
        registryLock.unlock()
        gates.forEach { $0.close() }
        return gates.filter(\.isBusy)
    }

    /// Whether every one of `gates` finished within `seconds`.
    static func drained(_ gates: [WorkspaceCommandRelayGate], within seconds: Double) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while gates.contains(where: \.isBusy) {
            guard Date() < deadline else { return false }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return true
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
        ) {
            // Read before the provider starts, so that the run's end finds it.
            if let runID = context.runID, let relay = ready.workspaceCommandRelay {
                await WorkspaceContainerToolList.load(for: runID, configuration: relay.configuration)
            }
            return .plan(ready)
        }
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
