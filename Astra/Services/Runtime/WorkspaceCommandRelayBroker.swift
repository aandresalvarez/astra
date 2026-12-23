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
    /// answered, and with the command it was started with: another run's provider that learned this folder and its nonce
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
        let answered = WorkspaceCommandRelayAnswered()
        let listener = HostControlBrokerDropListener(token: nonce, answer: { _, caller, file in
            WorkspaceCommandRelayBroker.answer(
                caller, holding: file, helperPath: helperPath, provider: provider.processID(),
                answered: answered, gate: gate, configuration: configuration
            )
        })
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

    /// Stop was pressed: a new command is answered with a refusal, and the
    /// folder stays so that the answer can be read.
    func refuseNewCommands() { gate.refuse() }
    var takesNewCommands: Bool { gate.isOpen }

    /// Takes no new command. One already running finishes on its own; the
    /// container's stop waits for it (`WorkspaceCommandRelayGate.closing`).
    func stop() {
        gate.close()
        listener.invalidate()
    }

    static func == (one: WorkspaceCommandRelayBroker, other: WorkspaceCommandRelayBroker) -> Bool { one === other }

    /// The answer to one call, or nil to refuse it. The request file only
    /// rings the bell: any process of this user can rewrite a file in `/tmp`,
    /// so the command and its folder are read from the helper process itself,
    /// which no other process can change. Each check runs between two reads of
    /// the process's start, so all of them are about one process, and each
    /// helper process is answered once.
    static func answer(
        _ caller: Int32, holding file: HostControlBrokerFileDrop.RequestFile, helperPath: String, provider: Int32?,
        answered: WorkspaceCommandRelayAnswered, gate: WorkspaceCommandRelayGate, configuration: WorkspaceToolConfiguration
    ) -> String? {
        guard let provider,
              let call = WorkspaceCommandRelayCaller.read(caller, checking: {
                  RemoteWorkspaceJobOwnerBinding.helper(caller, isExecutable: helperPath, startedBy: provider)
                      && WorkspaceCommandRelayWriter.process(caller, holds: file)
              }),
              answered.first(call.identity) else { return nil }
        return gate.admitting {
            WorkspaceCommandRelay.answer(arguments: call.arguments, directory: call.directory, configuration: configuration)
        } ?? WorkspaceCommandRelay.closedAnswer
    }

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

/// What a helper process asks for, as the kernel reports it: its arguments and
/// its current folder. Another process of the same user can rewrite a file but
/// not these, short of debugging the helper.
struct WorkspaceCommandRelayCaller {
    let identity: RuntimeProcessIdentity
    let arguments: [String]
    let directory: String

    /// Nil unless `checks` pass and the process is the same one before and
    /// after: a PID reused in between would change its start.
    static func read(_ processID: Int32, checking checks: () -> Bool) -> Self? {
        guard let before = RuntimeProcessIdentity.read(processID), checks(),
              let vector = arguments(processID), let directory = RuntimeProcessTable.workingDirectory(processID),
              !directory.isEmpty, RuntimeProcessIdentity.read(processID) == before else { return nil }
        return .init(identity: before, arguments: Array(vector.dropFirst()), directory: directory)
    }

    static func arguments(_ processID: Int32) -> [String]? {
        var limitName = [CTL_KERN, KERN_ARGMAX]
        var limit: Int32 = 0
        var limitSize = MemoryLayout<Int32>.size
        guard sysctl(&limitName, 2, &limit, &limitSize, nil, 0) == 0, limit > 0 else { return nil }
        var buffer = [UInt8](repeating: 0, count: Int(limit))
        var name = [CTL_KERN, KERN_PROCARGS2, processID]
        var size = buffer.count
        guard sysctl(&name, 3, &buffer, &size, nil, 0) == 0 else { return nil }
        return vector(fromProcessArguments: Array(buffer.prefix(size)))
    }

    /// `KERN_PROCARGS2` gives the argument count, the executable's path, NUL
    /// padding, then the arguments, each ending in NUL.
    static func vector(fromProcessArguments bytes: [UInt8]) -> [String]? {
        guard bytes.count > 4 else { return nil }
        let count = Int(Int32(littleEndian: bytes.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) }))
        guard count > 0 else { return nil }
        var offset = 4
        while offset < bytes.count, bytes[offset] != 0 { offset += 1 }
        while offset < bytes.count, bytes[offset] == 0 { offset += 1 }
        var vector: [String] = []
        while vector.count < count {
            guard let end = bytes[offset...].firstIndex(of: 0) else { return nil }
            vector.append(String(decoding: bytes[offset..<end], as: UTF8.self))
            offset = end + 1
        }
        return vector
    }
}

/// The helper processes a relay answered. A helper asks once, so a second
/// bell for one (a copy of its file, say) runs nothing.
final class WorkspaceCommandRelayAnswered: @unchecked Sendable {
    private let lock = NSLock()
    private var seen: Set<String> = []

    func first(_ process: RuntimeProcessIdentity) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return seen.insert("\(process.pid).\(process.startedSeconds).\(process.startedMicroseconds)").inserted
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

    /// Admits nothing more. The gate stays registered, so the container's stop
    /// still finds it and waits for a command that is running.
    func refuse() { lock.lock(); closed = true; lock.unlock() }

    func close() {
        refuse()
        Self.registryLock.lock(); Self.open[ObjectIdentifier(self)] = nil; Self.registryLock.unlock()
    }

    var isOpen: Bool { lock.lock(); defer { lock.unlock() }; return !closed }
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
