import Foundation
import SwiftData
import ASTRACore
import ASTRAModels

/// Removes what ASTRA made in Docker once nothing needs it: a task's container
/// with the task, and at launch whatever an earlier session left behind.
///
/// Only things that carry this app's labels and have a name ASTRA gives are
/// touched. Everything here can be made again from the project, so when Docker
/// does not answer the cleanup leaves things as they are for the next launch.
struct WorkspaceContainerCleanup: Sendable {
    typealias Label = WorkspaceContainerSpecification.Label

    enum TaskUse: Equatable, Sendable {
        /// No such task.
        case missing
        case idle
        /// Marked done. If it runs again, it gets a new container.
        case finished
        case running
        /// The store did not say.
        case unknown
    }

    var runner: any BinaryRunner = ProcessBinaryRunner()
    var app = WorkspaceContainerSpecification.currentApp
    var localDocker: @Sendable () async -> DockerRuntimeResolution? = {
        guard let docker = DockerRuntimeResolver.resolve(),
              case .local(let context) = await DockerContextProbe.resolve(
                  runner: ProcessBinaryRunner(), dockerRuntime: docker
              ) else { return nil }
        return context.pinning(docker)
    }
    var runtime: @Sendable () -> DockerRuntimeResolution? = { DockerRuntimeResolver.resolve() }

    /// The Docker behind one endpoint, whichever one is in use now.
    func docker(at endpoint: String?) async -> DockerRuntimeResolution? {
        guard let endpoint else { return await localDocker() }
        let context = DockerContextSnapshot(name: "", endpoint: endpoint)
        guard context.localEndpoint != nil, let runtime = runtime() else { return nil }
        return context.pinning(runtime)
    }

    // MARK: - One task

    /// The containers of the tasks that use one, read before a deletion.
    @MainActor
    static func containerNames(of tasks: [AgentTask]) -> [String] {
        tasks.compactMap {
            DockerWorkspaceMCPProjection.containerName(for: DockerExecutionPlanner.resolveEnvironment(for: $0), taskID: $0.id)
        }
    }

    /// For deleted tasks, once the deletion is saved. A duplicated workspace's
    /// tasks keep their ids, so another task can still own the container; the
    /// sweep removes it when none does.
    @MainActor
    func discard(_ names: [String], in context: ModelContext) { remove(Self.withoutOwner(names, in: context), force: true) }

    @MainActor
    static func withoutOwner(_ names: [String], in context: ModelContext) -> [String] {
        names.filter { name in UUID(uuidString: String(name.suffix(36))).map { use(ofTask: $0, in: context) == .missing } ?? true }
    }

    /// Leaves a container that is running alone.
    func discardStopped(_ names: [String]) { remove(names, force: false) }

    private func remove(_ names: [String], force: Bool) {
        guard !names.isEmpty else { return }
        Task.detached { await removing(names, force: force) }
    }

    func removing(_ names: [String], force: Bool) async {
        guard !names.isEmpty, let docker = await localDocker() else { return }
        for name in names {
            _ = await DockerImageBuildLock.shared.withLock(image: WorkspaceContainerService.containerLock(name)) {
                let removed = await run(["rm"] + (force ? ["-f"] : []) + ["-v", name], docker: docker)
                // With it go the services a Compose project ran beside it, and
                // the task's network. A container that stays keeps them.
                guard removed.isSuccess || removed.stderr.lowercased().contains("no such container") else { return }
                await WorkspaceContainerCompanions.remove(of: name, force: force) { await run($0, docker: docker, timeout: $1) }
            }
        }
    }

    /// Whether nothing runs in this container any more, after ending it.
    func confirmStopped(_ name: String, docker: DockerRuntimeResolution) async -> Bool {
        await DockerImageBuildLock.shared.withLock(image: WorkspaceContainerService.containerLock(name)) {
            let result = await run(DockerWorkspaceContainerStop.arguments(containerName: name), docker: docker)
            await WorkspaceContainerCompanions.stop(of: name) { await run($0, docker: docker, timeout: $1) }
            return result.isSuccess || result.stderr.lowercased().contains("no such container")
        } ?? false
    }

    // MARK: - Launch

    @MainActor
    static func use(ofTask id: UUID, in modelContext: ModelContext) -> TaskUse {
        guard let found = try? modelContext.fetch(FetchDescriptor<AgentTask>(predicate: #Predicate { $0.id == id })) else {
            return .unknown
        }
        guard !found.isEmpty else { return .missing }
        // A run that waits for the person's approval is still at work.
        if found.contains(where: { $0.status == .running || $0.status == .queued || $0.runs.contains { $0.status == .running } }) {
            return .running
        }
        return found.allSatisfy(\.isDone) ? .finished : .idle
    }

    func sweep(use: @escaping @MainActor @Sendable (UUID) -> TaskUse) async {
        guard let docker = await localDocker() else { return }
        await sweepContainers(docker: docker, use: use)
        await sweepNetworks(docker: docker, use: use)
        await sweepVolumes(docker: docker)
    }

    private func sweepContainers(
        docker: DockerRuntimeResolution, use: @escaping @MainActor @Sendable (UUID) -> TaskUse
    ) async {
        let rows = await list([
            "ps", "-a", "--filter", "label=\(Label.app)=\(app)",
            "--format", "{{.Names}}\t{{.State}}\t{{.Label \"\(Label.task)\"}}"
        ], fields: 3, docker: docker)
        for row in rows {
            let (name, isRunning) = (row[0], row[1] == "running")
            guard let id = UUID(uuidString: row[2]) else { continue }
            // The task's own container, or a service a Compose project runs
            // beside it, which is named after it.
            let own = DockerWorkspaceMCPProjection.containerName(taskID: id, app: app)
            if name == own || name.hasPrefix(own + ".") {
                _ = await DockerImageBuildLock.shared.withLock(image: WorkspaceContainerService.containerLock(own)) {
                    // Asked in this container's turn, so a run that starts now
                    // is either seen here or waits for the answer's effect.
                    switch await use(id) {
                    case .missing, .finished: await run(["rm", "-f", "-v", name], docker: docker)
                    // Left running when ASTRA quit in the middle of a run. One
                    // whose setup was cut short is replaced by the next run.
                    case .idle where isRunning: await run(DockerWorkspaceContainerStop.arguments(containerName: name), docker: docker)
                    case .idle, .running, .unknown: break
                    }
                }
            }
        }
    }

    /// A task's network goes once its containers stopped, as at a run's end.
    /// Docker refuses to remove one that a running container is still on.
    private func sweepNetworks(
        docker: DockerRuntimeResolution, use: @escaping @MainActor @Sendable (UUID) -> TaskUse
    ) async {
        let rows = await list([
            "network", "ls", "--filter", "label=\(Label.app)=\(app)", "--format", "{{.Name}}\t{{.Label \"\(Label.task)\"}}"
        ], fields: 2, docker: docker)
        for row in rows {
            guard let id = UUID(uuidString: row[1]) else { continue }
            let own = DockerWorkspaceMCPProjection.containerName(taskID: id, app: app)
            guard row[0] == WorkspaceContainerSpecification.networkName(for: own) else { continue }
            _ = await DockerImageBuildLock.shared.withLock(image: WorkspaceContainerService.containerLock(own)) {
                switch await use(id) {
                case .missing, .finished, .idle: await run(["network", "rm", row[0]], docker: docker)
                case .running, .unknown: break
                }
            }
        }
    }

    private func sweepVolumes(docker: DockerRuntimeResolution) async {
        let rows = await list([
            "volume", "ls", "--filter", "label=\(Label.app)=\(app)",
            "--format", "{{.Name}}\t{{.Label \"\(Label.checkout)\"}}"
        ], fields: 2, docker: docker)
        for row in rows where row[0].hasPrefix("astra-") && Self.isGone(row[1]) {
            await run(["volume", "rm", row[0]], docker: docker)
        }
    }

    /// Only a folder that is known to be gone counts. One that cannot be read,
    /// or that is on a disk that is not connected, may come back.
    static func isGone(_ path: String) -> Bool {
        func isMissing(_ path: String) -> Bool {
            var info = stat()
            return lstat(path, &info) != 0 && errno == ENOENT
        }
        guard isMissing(path), let kept = FilePathForm.ancestors(of: path).first(where: { !isMissing($0) }) else { return false }
        return kept != "/" && kept != "/Volumes"
    }

    // MARK: - Docker

    @discardableResult
    private func run(
        _ arguments: [String], docker: DockerRuntimeResolution, timeout: TimeInterval = WorkspaceContainerService.dockerTimeout
    ) async -> RunResult {
        await runner.run(path: docker.executablePath, args: arguments, timeout: timeout, environment: docker.environment)
    }

    private func list(_ arguments: [String], fields: Int, docker: DockerRuntimeResolution) async -> [[String]] {
        let result = await run(arguments, docker: docker)
        guard result.isSuccess else { return [] }
        return result.stdout.split(whereSeparator: \.isNewline)
            .map { $0.components(separatedBy: "\t") }.filter { $0.count == fields }
    }
}
