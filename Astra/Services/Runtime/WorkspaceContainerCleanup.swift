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
        /// Marked done. If it runs again, a new container starts from the
        /// project's finished setup.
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
                await run(["rm"] + (force ? ["-f"] : []) + ["-v", name], docker: docker)
            }
        }
    }

    /// Whether nothing runs in this container any more, after ending it. A
    /// setup's container belongs to whoever holds its turn; the next in line
    /// removes it.
    func confirmStopped(_ name: String, docker: DockerRuntimeResolution) async -> Bool {
        let setup = WorkspaceContainerService.setupContainerName("")
        let (lock, arguments) = name.hasPrefix(setup)
            ? (WorkspaceContainerService.setupLock(String(name.dropFirst(setup.count))), ["rm", "-f", "-v", name])
            : (WorkspaceContainerService.containerLock(name), DockerWorkspaceContainerStop.arguments(containerName: name))
        return await DockerImageBuildLock.shared.withLock(image: lock) {
            let result = await run(arguments, docker: docker)
            return result.isSuccess || result.stderr.lowercased().contains("no such container")
        } ?? false
    }

    /// The setup containers that tasks' receipts hold; their preparation
    /// recovery removes them.
    @MainActor
    static func preparingContainers(in context: ModelContext) -> Set<String>? {
        guard let records = try? RuntimeExecutionOwner.store(in: context).records() else { return nil }
        return Set(records.flatMap { $0.preparationContainers ?? [] }.map(\.name))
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

    /// `preparing` names the setup containers a task's receipt holds: another
    /// copy of ASTRA on the same store may be running one. Nil when the
    /// receipts could not be read.
    func sweep(use: @escaping @MainActor @Sendable (UUID) -> TaskUse, preparing: Set<String>? = []) async {
        guard let docker = await localDocker() else { return }
        await sweepContainers(docker: docker, use: use, preparing: preparing)
        await sweepVolumes(docker: docker)
        await sweepSetupImages(docker: docker)
    }

    private func sweepContainers(
        docker: DockerRuntimeResolution, use: @escaping @MainActor @Sendable (UUID) -> TaskUse, preparing: Set<String>?
    ) async {
        let rows = await list([
            "ps", "-a", "--filter", "label=\(Label.app)=\(app)",
            "--format", "{{.Names}}\t{{.State}}\t{{.Label \"\(Label.task)\"}}\t{{.Label \"\(Label.setup)\"}}"
        ], fields: 4, docker: docker)
        for row in rows {
            let (name, isRunning) = (row[0], row[1] == "running")
            if let id = UUID(uuidString: row[2]), name == DockerWorkspaceMCPProjection.containerName(taskID: id, app: app) {
                _ = await DockerImageBuildLock.shared.withLock(image: WorkspaceContainerService.containerLock(name)) {
                    // Asked in this container's turn, so a run that starts now
                    // is either seen here or waits for the answer's effect.
                    switch await use(id) {
                    case .missing, .finished: await run(["rm", "-f", "-v", name], docker: docker)
                    // Left running when ASTRA quit in the middle of a run.
                    case .idle where isRunning: await run(DockerWorkspaceContainerStop.arguments(containerName: name), docker: docker)
                    case .idle, .running, .unknown: break
                    }
                }
            } else if !row[3].isEmpty, name == WorkspaceContainerService.setupContainerName(row[3]),
                      preparing?.contains(name) == false {
                // Whoever holds the lock is using it; afterwards it is gone.
                _ = await DockerImageBuildLock.shared.withLock(image: WorkspaceContainerService.setupLock(row[3])) {
                    await run(["rm", "-f", "-v", name], docker: docker)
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

    private func sweepSetupImages(docker: DockerRuntimeResolution) async {
        let identifiers = Set(await list([
            "image", "ls", "-q", "--no-trunc", "--filter", "label=\(Label.app)=\(app)", "--filter", "label=\(Label.setup)"
        ], fields: 1, docker: docker).map { $0[0] })
        for identifier in identifiers.sorted() {
            func describe() async -> WorkspaceContainerImageDescription? {
                let answer = await run(WorkspaceContainerImageDescription.arguments(image: identifier), docker: docker)
                return answer.isSuccess ? WorkspaceContainerImageDescription(answer.stdout) : nil
            }
            guard let image = await describe() else { continue }
            let tags = image.tags ?? []
            if tags.isEmpty, let key = image.config?.labels?[Label.setup] {
                // A setup that ran again took the name, or one is about to name
                // it: its setup's turn tells which. Docker keeps it while a
                // container still needs it.
                _ = await DockerImageBuildLock.shared.withLock(image: WorkspaceContainerService.setupLock(key)) {
                    guard await describe()?.tags?.isEmpty ?? true else { return }
                    await run(["image", "rm", identifier], docker: docker)
                }
            } else if let checkout = image.config?.labels?[Label.checkout], Self.isGone(checkout) {
                for tag in tags where tag.hasPrefix(WorkspaceContainerService.setupRepository + ":") {
                    await run(["image", "rm", tag], docker: docker)
                }
            }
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
    private func run(_ arguments: [String], docker: DockerRuntimeResolution) async -> RunResult {
        await runner.run(
            path: docker.executablePath, args: arguments,
            timeout: WorkspaceContainerService.dockerTimeout, environment: docker.environment
        )
    }

    private func list(_ arguments: [String], fields: Int, docker: DockerRuntimeResolution) async -> [[String]] {
        let result = await run(arguments, docker: docker)
        guard result.isSuccess else { return [] }
        return result.stdout.split(whereSeparator: \.isNewline)
            .map { $0.components(separatedBy: "\t") }.filter { $0.count == fields }
    }
}
