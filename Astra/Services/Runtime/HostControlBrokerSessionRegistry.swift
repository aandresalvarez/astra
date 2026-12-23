import Darwin
import Foundation
import SwiftData
import ASTRACore
import ASTRAModels
import ASTRAPersistence
import HostControlToolSupport

protocol HostControlBrokerSessionManaging: AnyObject {
    func isAvailable() -> Bool

    @MainActor
    func prepare(
        task: AgentTask,
        runID: UUID?,
        runtime: AgentRuntimeID?,
        capabilityScope: TaskCapabilityPromptScope,
        requiredTools: [String],
        currentDirectory: String,
        sshRoute: RemoteWorkspaceSSHRoute?
    ) -> Bool

    func registerProviderProcess(taskID: UUID, runID: UUID?, processID: Int32)
    /// Answers every later request of the run with a refusal, until `stop`.
    func refuseNewRequests(taskID: UUID, runID: UUID?)
    func stop(taskID: UUID, runID: UUID?)
}

final class HostControlBrokerSessionManager: HostControlBrokerSessionManaging {
    private let expectedHelperPath: String

    init(expectedHelperPath: String = HostControlBrokerReadiness.helperPath) {
        self.expectedHelperPath = expectedHelperPath
    }

    func isAvailable() -> Bool {
        HostControlBrokerReadiness.isAvailable(expectedHelperPath: expectedHelperPath)
    }

    @MainActor
    func prepare(
        task: AgentTask,
        runID: UUID?,
        runtime: AgentRuntimeID?,
        capabilityScope: TaskCapabilityPromptScope,
        requiredTools: [String],
        currentDirectory: String,
        sshRoute: RemoteWorkspaceSSHRoute?
    ) -> Bool {
        HostControlBrokerSessionRegistry.shared.prepare(
            task: task,
            runID: runID,
            runtime: runtime,
            capabilityScope: capabilityScope,
            requiredTools: requiredTools,
            currentDirectory: currentDirectory,
            sshRoute: sshRoute,
            expectedHelperPath: expectedHelperPath
        )
    }

    func registerProviderProcess(taskID: UUID, runID: UUID?, processID: Int32) {
        HostControlBrokerSessionRegistry.shared.registerProviderProcess(
            taskID: taskID,
            runID: runID,
            processID: processID
        )
    }

    func refuseNewRequests(taskID: UUID, runID: UUID?) {
        HostControlBrokerSessionRegistry.shared.refuseNewRequests(taskID: taskID, runID: runID)
    }

    func stop(taskID: UUID, runID: UUID?) {
        HostControlBrokerSessionRegistry.shared.stop(taskID: taskID, runID: runID)
    }
}

final class HostControlBrokerSessionRegistry: @unchecked Sendable {
    static let shared = HostControlBrokerSessionRegistry()

    private struct SessionKey: Hashable {
        let taskID: UUID
        let runID: String
    }

    private let lock = NSLock()
    private var sessions: [SessionKey: HostControlBrokerSession] = [:]
    private struct HistoryKey: Hashable {
        let session: SessionKey
        let ownerID: PersistentIdentifier
    }
    private var historyReaders: [HistoryKey: any TaskHistoryReading] = [:]
    private var storeContainers: [HistoryKey: ModelContainer] = [:]
    private var mailReaders: [SessionKey: any BrokeredMailReading] = [:]
    private var externalActionRequesters: [SessionKey: any BrokeredExternalActionRequesting] = [:]

    func bindMailReader(_ reader: any BrokeredMailReading, taskID: UUID, runID: UUID) {
        let previous = lock.withLock { mailReaders.updateValue(reader, forKey: sessionKey(taskID: taskID, runID: runID)) }
        if let previous, previous !== reader { previous.closeMailAccess() }
    }

    func mailReader(taskID: UUID, runID: UUID?) -> (any BrokeredMailReading)? {
        lock.withLock { mailReaders[sessionKey(taskID: taskID, runID: runID)] }
    }

    func unbindMailReader(taskID: UUID, runID: UUID) {
        let reader = lock.withLock { mailReaders.removeValue(forKey: sessionKey(taskID: taskID, runID: runID)) }
        reader?.closeMailAccess()
    }

    /// Bind the durable store before handing a detached execution task to a
    /// provider: the run's history, and the credential grants saved since its
    /// launch copy was made, are read from it.
    func bindHistory(container: ModelContainer, taskID: UUID, runID: UUID, ownerID: PersistentIdentifier) {
        let key = HistoryKey(session: sessionKey(taskID: taskID, runID: runID), ownerID: ownerID)
        lock.lock()
        historyReaders[key] = TaskHistoryEvidenceReader(container: container, taskID: taskID, ownerID: ownerID)
        storeContainers[key] = container
        lock.unlock()
    }

    func historyReader(taskID: UUID, runID: UUID?, ownerID: PersistentIdentifier) -> (any TaskHistoryReading)? {
        lock.lock()
        defer { lock.unlock() }
        return historyReaders[HistoryKey(session: sessionKey(taskID: taskID, runID: runID), ownerID: ownerID)]
    }

    func unbindHistory(taskID: UUID, runID: UUID, ownerID: PersistentIdentifier) {
        let key = HistoryKey(session: sessionKey(taskID: taskID, runID: runID), ownerID: ownerID)
        lock.lock()
        historyReaders.removeValue(forKey: key)
        storeContainers.removeValue(forKey: key)
        lock.unlock()
    }

    private func storeContainer(taskID: UUID, runID: UUID?, ownerID: PersistentIdentifier) -> ModelContainer? {
        let key = HistoryKey(session: sessionKey(taskID: taskID, runID: runID), ownerID: ownerID)
        return lock.withLock { storeContainers[key] }
    }

    /// Bind ASTRA's side of this run's writes before the provider launches: the
    /// only way a broker request can lead to one (`BrokeredExternalActionHandler`).
    /// A session prepared without a binding answers every write request as
    /// waiting for the user's review.
    func bindExternalActions(_ requester: any BrokeredExternalActionRequesting, taskID: UUID, runID: UUID) {
        lock.lock()
        externalActionRequesters[sessionKey(taskID: taskID, runID: runID)] = requester
        lock.unlock()
    }

    func externalActionRequester(taskID: UUID, runID: UUID?) -> (any BrokeredExternalActionRequesting)? {
        lock.lock()
        defer { lock.unlock() }
        return externalActionRequesters[sessionKey(taskID: taskID, runID: runID)]
    }

    func unbindExternalActions(taskID: UUID, runID: UUID) {
        lock.lock()
        externalActionRequesters.removeValue(forKey: sessionKey(taskID: taskID, runID: runID))
        lock.unlock()
    }

    private init() {}

    @MainActor
    @discardableResult
    func prepare(
        task: AgentTask,
        runID: UUID?,
        runtime: AgentRuntimeID?,
        capabilityScope: TaskCapabilityPromptScope,
        requiredTools: [String],
        currentDirectory: String,
        sshRoute: RemoteWorkspaceSSHRoute? = nil,
        expectedHelperPath: String = HostControlBrokerReadiness.helperPath,
        secretStore: SecretStore = KeychainSecretStore()
    ) -> Bool {
        guard !requiredTools.isEmpty else { return false }
        guard HostControlBrokerReadiness.isAvailable(
            expectedHelperPath: expectedHelperPath
        ) else {
            return false
        }

        let requester = externalActionRequester(taskID: task.id, runID: runID)
        let ownerID = task.launchSourceTaskOwnerID ?? task.persistentModelID
        // `task` is the run's launch copy. What was allowed after it was made,
        // such as an open offer Auto answered during the preflight, is only on
        // the saved task.
        let savedCredentialLabels = storeContainer(taskID: task.id, runID: runID, ownerID: ownerID).map {
            TaskRuntimePermissionGrants.savedCredentialLabels(
                taskID: task.id, ownerID: ownerID, runtime: runtime, in: $0
            )
        } ?? []
        let connectors = Self.brokeredConnectorInputs(
            task: task,
            runtime: runtime,
            capabilityScope: capabilityScope,
            requiredTools: requiredTools,
            savedCredentialLabels: savedCredentialLabels,
            opensWithoutApproval: requester?.mayAllowHeldBackConnectors == true,
            secretStore: secretStore
        )
        let executionEnvironment = DockerExecutionPlanner.resolveEnvironment(for: task)
        let hostEnvironment = HostControlPlaneMCPProjection.environmentVariables(
            task: task,
            environment: executionEnvironment,
            currentDirectory: currentDirectory,
            runID: runID,
            capabilityScope: capabilityScope,
            precomputedRuntimeRequirements: TaskRuntimeRequirementSet(
                hostControlTools: requiredTools,
                requiresDockerWorkspaceShell: false,
                requiresBrowserControl: false
            ),
            sshRoute: sshRoute
        )
        var environment = ProcessInfo.processInfo.environment
        environment.merge(connectors.environment) { _, brokerValue in brokerValue }
        environment.merge(hostEnvironment) { _, brokerValue in brokerValue }

        let configuration = HostControlToolConfiguration.fromEnvironment(environment)
        let reader = historyReader(taskID: task.id, runID: runID, ownerID: ownerID)
        let session = HostControlBrokerSession(
            configuration: configuration,
            expectedHelperPath: expectedHelperPath,
            withholdingObserver: BrokeredCredentialWithholdingRecorder(taskID: task.id, runID: runID),
            historyReader: reader ?? task.modelContext.map { TaskHistoryEvidenceReader(container: $0.container, taskID: task.id, ownerID: ownerID) },
            externalActionRequester: requester,
            mailReader: mailReader(taskID: task.id, runID: runID),
            sealedCredentials: connectors.sealed
        )
        guard let socketPath = session.start(
            allowsFileDropFallback: runtime.map(Self.providerSandboxedRuntimes.contains) == true
        ) else { return false }

        let key = sessionKey(taskID: task.id, runID: runID)
        lock.lock()
        let previous = sessions.updateValue(session, forKey: key)
        lock.unlock()
        previous?.invalidate()
        session.socketPath = socketPath
        return true
    }

    /// What one run's broker is given for its connectors.
    struct BrokeredConnectorBrokerInputs {
        /// The broker's environment: unsealed credentials, and the names of the
        /// ones held back.
        var environment: [String: String]
        /// Held-back values the broker may use once ASTRA allows their
        /// connector, or nil where ASTRA would ask the user first.
        var sealed: BrokeredSealedCredentials?
    }

    /// The connector credentials the broker may unseal for this run.
    ///
    /// Reachability decides which routes a run *may* use; it must never decide
    /// which secrets a run may unseal. A narrated connector already cleared the
    /// first-use approval gate in `AgentRuntimeLaunchPreflight` — the launch
    /// does not reach here otherwise — so it keeps the full exposure the user
    /// approved. A connector that is reachable but not narrated never met that
    /// gate, so it may only unseal a credential an existing durable grant
    /// already covers: one `task` carries, or one of `savedCredentialLabels`,
    /// which the saved task grants now. A run passes its launch copy as `task`,
    /// whose grants miss any saved after the copy was made.
    ///
    /// What the unapproved offered route does *not* do is disappear. It stays in
    /// the manifest and the tool stays callable, because withdrawing a route
    /// mid-launch is exactly what the offered tier is forbidden to do — so the
    /// agent finds a working tool with no credentials behind it. That gap used
    /// to be silent, and silence reads as "the user never set this up": in
    /// production an agent told a user their verified Jira credentials were
    /// missing, and the user re-saved correct credentials twice. So the withheld
    /// set is projected too, by name, under
    /// `ASTRA_CONNECTOR_CREDENTIALS_WITHHELD` — never a value, and only into the
    /// broker's own configuration, never the agent's environment. The broker can
    /// then say "held back", which is true, instead of "absent", which is not.
    ///
    /// Where the run's level asks nothing (`opensWithoutApproval`), the held-back
    /// values also travel apart from the environment, so a read can open one
    /// after ASTRA saves that it allowed it (`BrokeredCredentialOpener`).
    @MainActor
    static func brokeredConnectorEnvironment(
        task: AgentTask,
        runtime: AgentRuntimeID?,
        capabilityScope: TaskCapabilityPromptScope,
        requiredTools: [String],
        secretStore: SecretStore = KeychainSecretStore()
    ) -> [String: String] {
        brokeredConnectorInputs(
            task: task,
            runtime: runtime,
            capabilityScope: capabilityScope,
            requiredTools: requiredTools,
            secretStore: secretStore
        ).environment
    }

    @MainActor
    static func brokeredConnectorInputs(
        task: AgentTask,
        runtime: AgentRuntimeID?,
        capabilityScope: TaskCapabilityPromptScope,
        requiredTools: [String],
        savedCredentialLabels: [String] = [],
        opensWithoutApproval: Bool = false,
        secretStore: SecretStore = KeychainSecretStore()
    ) -> BrokeredConnectorBrokerInputs {
        let brokeredTools = Set(requiredTools.map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        })
        let brokeredConnectors = capabilityScope.reachableConnectors.filter {
            !$0.isStanfordOutlookMail
                && HostControlPlaneMCPProjection.brokerOwnsConnectorConfiguration($0.serviceType)
                && HostControlPlaneMCPProjection.connectorToolName($0.serviceType)
                    .map(brokeredTools.contains) == true
        }
        let narratedConnectorIDs = Set(capabilityScope.connectors.map(\.id))
        let approvedLabels = Set(TaskRuntimePermissionGrants.approvedCredentialLabels(
            for: task,
            runtime: runtime
        )).union(savedCredentialLabels)
        // One projection over the whole set, not one per tier merged after the
        // fact. Two projections each emit an `ASTRA_CONNECTORS` manifest and
        // each compute aliases within their own subset, so merging them either
        // drops a connector from the manifest — the broker then answers "No …
        // connector is projected into ASTRA_CONNECTORS" for a route the prompt
        // just advertised — or hands two connectors the same alias and env
        // prefix. The tier distinction belongs in the credential policy, not in
        // the manifest.
        //
        // Expressing the narrated tier as approved labels is exact rather than
        // approximate: `exposeAllCredentials` differs from an approved-label
        // set only by the credentials that have no value (which project
        // nothing) and by the non-HTTP compatibility carve-out, which no
        // broker-owned service type is eligible for.
        let narratedApprovedLabels = Set(ConnectorRuntimeProjection(
            connectors: brokeredConnectors.filter { narratedConnectorIDs.contains($0.id) },
            secretStore: secretStore,
            credentialExposurePolicy: .allowAllCredentials
        ).configuredCredentialLabels())
        let exposedLabels = narratedApprovedLabels.union(approvedLabels)
        // The bindings' default rides along, so a call that names no account
        // reaches the one the person made default instead of being refused.
        var environment = ConnectorRuntimeProjection(
            connectors: brokeredConnectors,
            secretStore: secretStore,
            credentialExposurePolicy: .approvedLabels(exposedLabels),
            defaultConnectorIDs: capabilityScope.defaultConnectorIDs
        ).environmentVariables()
        var withheld = BrokeredCredentialWithholdingProjection.manifest(
            connectors: brokeredConnectors,
            secretStore: secretStore,
            exposedCredentialLabels: exposedLabels
        )
        guard !withheld.isEmpty else {
            return BrokeredConnectorBrokerInputs(environment: environment, sealed: nil)
        }
        var sealed: BrokeredSealedCredentials?
        if opensWithoutApproval {
            for index in withheld.connectors.indices {
                withheld.connectors[index].consent = .notAsked
            }
            let heldBackKeys = Set(withheld.connectors.flatMap { $0.credentials.map(\.envKey) })
            let opened = ConnectorRuntimeProjection(
                connectors: brokeredConnectors,
                secretStore: secretStore,
                credentialExposurePolicy: .allowAllCredentials,
                defaultConnectorIDs: capabilityScope.defaultConnectorIDs
            ).environmentVariables()
            sealed = opened["ASTRA_CONNECTORS"].map { connectorsJSON in
                BrokeredSealedCredentials(
                    connectorsJSON: connectorsJSON,
                    environment: opened.filter { heldBackKeys.contains($0.key) }
                )
            }
        }
        if let encoded = withheld.encoded() {
            environment[BrokeredConnectorCredentialWithholdingManifest.environmentKey] = encoded
        }
        return BrokeredConnectorBrokerInputs(environment: environment, sealed: sealed)
    }

    /// Runtimes that wrap the provider process in a sandbox of their own making,
    /// which ASTRA does not author and cannot widen.
    ///
    /// Codex is here because its `workspace-write` seatbelt denies `connect(2)`
    /// on the broker socket outright, so the relay has no transport at all
    /// without the file drop. Membership buys a run nothing except that
    /// fallback: the socket is still tried first and still wins whenever it
    /// works, including on a Codex run that resolved to `danger-full-access`
    /// and therefore has no sandbox to trip over.
    static let providerSandboxedRuntimes: Set<AgentRuntimeID> = [.codexCLI]

    func endpoint(taskID: UUID, runID: UUID?) -> String? {
        let key = sessionKey(taskID: taskID, runID: runID)
        lock.lock()
        defer { lock.unlock() }
        return sessions[key]?.socketPath
    }

    func fileDrop(taskID: UUID, runID: UUID?) -> (directory: String, token: String)? {
        let key = sessionKey(taskID: taskID, runID: runID)
        lock.lock()
        defer { lock.unlock() }
        return sessions[key]?.fileDrop
    }

    func registerProviderProcess(taskID: UUID, runID: UUID?, processID: Int32) {
        let key = sessionKey(taskID: taskID, runID: runID)
        lock.lock()
        let session = sessions[key]
        lock.unlock()
        session?.registerProviderProcess(processID)
    }

    func refuseNewRequests(taskID: UUID, runID: UUID?) {
        let key = sessionKey(taskID: taskID, runID: runID)
        lock.withLock { sessions[key] }?.refuseNewRequests()
    }

    func stop(taskID: UUID, runID: UUID?) {
        let key = sessionKey(taskID: taskID, runID: runID)
        lock.lock()
        let session = sessions.removeValue(forKey: key)
        lock.unlock()
        session?.invalidate()
    }

    private func sessionKey(taskID: UUID, runID: UUID?) -> SessionKey {
        SessionKey(taskID: taskID, runID: runID?.uuidString ?? "run")
    }
}

private final class HostControlBrokerSession: @unchecked Sendable {
    private static let maximumRequestBytes = 1_048_576

    private let server: HostControlMCPServer
    private let expectedHelperPath: String
    private let processCondition = NSCondition()
    private let serverLock = NSLock()
    private let connectionLock = NSLock()
    private let listenerQueue = DispatchQueue(label: "com.coral.astra.host-control-broker.listener")
    private let connectionQueue = DispatchQueue(
        label: "com.coral.astra.host-control-broker.connections",
        attributes: .concurrent
    )
    private var providerProcessID: Int32?
    private var listenerDescriptor: Int32 = -1
    private var listenerSource: DispatchSourceRead?
    private var connectionDescriptors: Set<Int32> = []
    private var invalidated = false
    private var dropListener: HostControlBrokerDropListener?
    fileprivate var socketPath: String?
    fileprivate var fileDrop: (directory: String, token: String)?

    init(
        configuration: HostControlToolConfiguration,
        expectedHelperPath: String,
        withholdingObserver: BrokeredCredentialWithholdingObserving? = nil,
        historyReader: (any TaskHistoryReading)? = nil,
        externalActionRequester: (any BrokeredExternalActionRequesting)? = nil,
        mailReader: (any BrokeredMailReading)? = nil,
        sealedCredentials: BrokeredSealedCredentials? = nil
    ) {
        server = HostControlMCPServer(
            configuration: configuration,
            withholdingObserver: withholdingObserver,
            historyReader: historyReader,
            externalActionRequester: externalActionRequester,
            mailReader: mailReader,
            sealedCredentials: sealedCredentials
        )
        self.expectedHelperPath = Self.canonicalPath(expectedHelperPath)
    }

    func start(allowsFileDropFallback: Bool = false) -> String? {
        let candidatePath = "/tmp/astra-host-control-\(UUID().uuidString.lowercased()).sock"
        guard let path = try? HostControlBrokerIPC.validatedSocketPath(candidatePath) else {
            return nil
        }

        let descriptor = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return nil }
        guard Self.bindListener(descriptor: descriptor, path: path) else {
            Darwin.close(descriptor)
            return nil
        }
        guard chmod(path, S_IRUSR | S_IWUSR) == 0,
              Darwin.listen(descriptor, 8) == 0 else {
            Darwin.close(descriptor)
            unlink(path)
            return nil
        }

        _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
        let currentFlags = fcntl(descriptor, F_GETFL)
        if currentFlags >= 0 {
            _ = fcntl(descriptor, F_SETFL, currentFlags | O_NONBLOCK)
        }

        let source = DispatchSource.makeReadSource(
            fileDescriptor: descriptor,
            queue: listenerQueue
        )
        connectionLock.lock()
        listenerDescriptor = descriptor
        listenerSource = source
        socketPath = path
        connectionLock.unlock()
        source.setEventHandler { [weak self] in
            self?.acceptConnections()
        }
        source.resume()
        if allowsFileDropFallback {
            startFileDropFallback()
        }
        return path
    }

    /// A failure here is not a launch failure. The socket is up either way, and
    /// a run with no fallback is exactly what every provider outside
    /// `providerSandboxedRuntimes` already runs with.
    private func startFileDropFallback() {
        let token = HostControlBrokerFileDrop.newToken()
        let listener = HostControlBrokerDropListener(
            token: token,
            // The same two questions the socket asks of `LOCAL_PEERPID`, asked
            // of a PID the caller supplied. Weaker input, identical checks.
            authorize: { [weak self] processID in
                guard let self else { return false }
                return Self.canonicalExecutablePath(processID: processID) == self.expectedHelperPath
                    && self.helperBelongsToProvider(processID)
            },
            handle: { [weak self] line in
                guard let self else { return "" }
                self.serverLock.lock()
                defer { self.serverLock.unlock() }
                return self.server.handleLine(line) ?? ""
            }
        )
        let candidate = "/tmp/astra-host-control-\(UUID().uuidString.lowercased())"
        guard let directory = listener.start(candidateDirectory: candidate) else { return }
        connectionLock.lock()
        dropListener = listener
        fileDrop = (directory: directory, token: token)
        connectionLock.unlock()
    }

    func registerProviderProcess(_ processID: Int32) {
        processCondition.lock()
        providerProcessID = processID
        processCondition.broadcast()
        processCondition.unlock()
    }

    func refuseNewRequests() { server.refuseNewCalls() }

    func invalidate() {
        processCondition.lock()
        processCondition.broadcast()
        processCondition.unlock()

        connectionLock.lock()
        guard !invalidated else {
            connectionLock.unlock()
            return
        }
        invalidated = true
        server.cancelActiveOperations()
        let source = listenerSource
        let descriptor = listenerDescriptor
        let path = socketPath
        let drop = dropListener
        dropListener = nil
        fileDrop = nil
        listenerSource = nil
        listenerDescriptor = -1
        for connection in connectionDescriptors {
            Darwin.shutdown(connection, SHUT_RDWR)
        }
        connectionLock.unlock()

        drop?.invalidate()
        source?.cancel()
        if source != nil {
            listenerQueue.sync {}
        }
        if descriptor >= 0 {
            Darwin.close(descriptor)
        }
        if let path {
            unlink(path)
        }
    }

    private func acceptConnections() {
        connectionLock.lock()
        let descriptor = listenerDescriptor
        let isInvalidated = invalidated
        connectionLock.unlock()
        guard descriptor >= 0, !isInvalidated else { return }

        while true {
            let connection = Darwin.accept(descriptor, nil, nil)
            guard connection >= 0 else {
                if errno == EINTR {
                    continue
                }
                return
            }
            _ = fcntl(connection, F_SETFD, FD_CLOEXEC)
            let connectionFlags = fcntl(connection, F_GETFL)
            if connectionFlags >= 0 {
                _ = fcntl(connection, F_SETFL, connectionFlags & ~O_NONBLOCK)
            }
            var noSigPipe: Int32 = 1
            _ = setsockopt(
                connection,
                SOL_SOCKET,
                SO_NOSIGPIPE,
                &noSigPipe,
                socklen_t(MemoryLayout<Int32>.size)
            )

            connectionLock.lock()
            if invalidated {
                connectionLock.unlock()
                Darwin.close(connection)
                return
            }
            connectionDescriptors.insert(connection)
            connectionLock.unlock()
            connectionQueue.async { [weak self] in
                guard let self else {
                    Darwin.close(connection)
                    return
                }
                self.serveConnection(connection)
            }
        }
    }

    private func serveConnection(_ descriptor: Int32) {
        defer {
            connectionLock.lock()
            connectionDescriptors.remove(descriptor)
            connectionLock.unlock()
            Darwin.close(descriptor)
        }

        guard let helperProcessID = Self.peerProcessID(descriptor: descriptor),
              Self.canonicalExecutablePath(processID: helperProcessID) == expectedHelperPath,
              helperBelongsToProvider(helperProcessID) else {
            return
        }

        var pending = Data()
        var chunk = [UInt8](repeating: 0, count: 16_384)
        while true {
            let count = chunk.withUnsafeMutableBytes { buffer in
                Darwin.read(descriptor, buffer.baseAddress, buffer.count)
            }
            if count == 0 {
                return
            }
            if count < 0 {
                if errno == EINTR {
                    continue
                }
                return
            }
            pending.append(contentsOf: chunk.prefix(count))
            guard pending.count <= Self.maximumRequestBytes else {
                _ = Self.writeLine(
                    Self.errorResponse(
                        requestLine: "",
                        message: "ASTRA host-control broker request exceeded its size limit."
                    ),
                    to: descriptor
                )
                return
            }

            while let newlineIndex = pending.firstIndex(of: 0x0A) {
                var line = String(decoding: pending[..<newlineIndex], as: UTF8.self)
                pending.removeSubrange(...newlineIndex)
                if line.last == "\r" {
                    line.removeLast()
                }
                guard !line.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    continue
                }

                serverLock.lock()
                let response = server.handleLine(line) ?? ""
                serverLock.unlock()
                guard Self.writeLine(response, to: descriptor) else {
                    return
                }
            }
        }
    }

    private func helperBelongsToProvider(_ helperProcessID: Int32) -> Bool {
        processCondition.lock()
        if providerProcessID == nil {
            _ = processCondition.wait(until: Date().addingTimeInterval(2))
        }
        let providerProcessID = providerProcessID
        processCondition.unlock()
        guard let providerProcessID else { return false }

        var current = helperProcessID
        for _ in 0..<8 {
            guard let parent = Self.parentProcessID(of: current), parent > 1 else {
                return false
            }
            if parent == providerProcessID {
                return true
            }
            current = parent
        }
        return false
    }

    private static func bindListener(descriptor: Int32, path: String) -> Bool {
        var address = sockaddr_un()
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        address.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(path.utf8)
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        guard pathBytes.count < capacity else { return false }
        withUnsafeMutableBytes(of: &address.sun_path) { destination in
            destination.initializeMemory(as: UInt8.self, repeating: 0)
            pathBytes.withUnsafeBytes { source in
                destination.copyBytes(from: source)
            }
        }
        return withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(
                    descriptor,
                    $0,
                    socklen_t(MemoryLayout<sockaddr_un>.size)
                ) == 0
            }
        }
    }

    private static func peerProcessID(descriptor: Int32) -> Int32? {
        var processID: pid_t = 0
        var size = socklen_t(MemoryLayout<pid_t>.size)
        let result = getsockopt(
            descriptor,
            SOL_LOCAL,
            LOCAL_PEERPID,
            &processID,
            &size
        )
        return result == 0 && processID > 1 ? Int32(processID) : nil
    }

    private static func writeLine(_ line: String, to descriptor: Int32) -> Bool {
        let data = Data((line + "\n").utf8)
        return data.withUnsafeBytes { buffer in
            guard let baseAddress = buffer.baseAddress else { return true }
            var offset = 0
            while offset < buffer.count {
                let written = Darwin.write(
                    descriptor,
                    baseAddress.advanced(by: offset),
                    buffer.count - offset
                )
                if written < 0 {
                    if errno == EINTR {
                        continue
                    }
                    return false
                }
                guard written > 0 else { return false }
                offset += written
            }
            return true
        }
    }

    private static func canonicalExecutablePath(processID: Int32) -> String {
        var buffer = [CChar](repeating: 0, count: 4_096)
        let length = proc_pidpath(processID, &buffer, UInt32(buffer.count))
        guard length > 0 else { return "" }
        return canonicalPath(String(cString: buffer))
    }

    private static func canonicalPath(_ path: String) -> String {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
    }

    private static func parentProcessID(of processID: Int32) -> Int32? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(processID, PROC_PIDTBSDINFO, 0, &info, size) == size else {
            return nil
        }
        return Int32(info.pbi_ppid)
    }

    private static func errorResponse(requestLine: String, message: String) -> String {
        let requestID: Any = {
            guard let data = requestLine.data(using: .utf8),
                  let request = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return NSNull()
            }
            return request["id"] ?? NSNull()
        }()
        let response: [String: Any] = [
            "jsonrpc": "2.0",
            "id": requestID,
            "error": [
                "code": -32000,
                "message": message
            ]
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: response),
              let line = String(data: data, encoding: .utf8) else {
            return #"{"jsonrpc":"2.0","id":null,"error":{"code":-32000,"message":"ASTRA host-control broker rejected the request."}}"#
        }
        return line
    }
}
