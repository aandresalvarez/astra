import Foundation
import ASTRACore
import ASTRAModels
import ASTRAPersistence

/// Gets a chosen container's image ready before any task needs it, and says
/// how far that is.
///
/// Only the image: building or downloading it runs no project code in the
/// project's folder. The project's setup runs in each task's own container
/// when it is made. Docker holds the truth: what is kept here is only the work
/// under way and why the last attempt failed. A task that starts meanwhile
/// waits for the same image through `WorkspaceContainerService`, which lets one
/// of the two build it.
@MainActor
final class WorkspaceContainerPreparer: ObservableObject {
    static let shared = WorkspaceContainerPreparer()

    enum State: Equatable, Sendable {
        case building
        case downloading
        case ready
        case failed(WorkspaceContainerProblem)
        case noDocker(DockerTrouble)

        var isWorking: Bool {
            switch self {
            case .building, .downloading: true
            case .ready, .failed, .noDocker: false
            }
        }
    }

    /// One environment in one checkout.
    struct Key: Hashable, Sendable {
        var environmentID: String
        var checkout: String
    }

    struct Request: Sendable {
        var environment: WorkspaceExecutionEnvironment
        var specification: WorkspaceContainerSpecification
        var key: Key { Key(environmentID: environment.id, checkout: specification.checkoutPath) }
    }

    /// What a plain Dockerfile's image said about itself.
    struct ImageAnswer: Equatable, Sendable {
        var imageID: String
        var workspacePath: String
    }

    enum DockerStart: Equatable, Sendable {
        case idle
        case starting
        /// Nothing here could open it, or it did not answer in two minutes.
        case failed
    }

    @Published private(set) var states: [Key: State] = [:]
    @Published private(set) var dockerStart = DockerStart.idle
    private(set) var answers: [Key: ImageAnswer] = [:]

    private let service: WorkspaceContainerService
    private let connection: LocalDockerConnection
    private let paths: any DockerImageWorkspacePathResolving
    private let starter: DockerStarter
    private let answerInterval: Duration
    private let startLimit: Duration
    private var work: [Key: Task<Void, Never>] = [:]
    private var tokens: [Key: UUID] = [:]
    /// The image each container was found ready with. A name can be given to
    /// another image, which is then checked like a new one.
    private var verified: [Key: String] = [:]
    /// Images the person asked to build again, until that worked.
    private var rebuilds: Set<Key> = []
    /// Docker being opened, also after the wait for it ended, so that asking
    /// again never opens it twice at once.
    private var opening: Opening?

    init(
        service: WorkspaceContainerService = WorkspaceContainerService(),
        connection: LocalDockerConnection = LocalDockerConnection(),
        paths: any DockerImageWorkspacePathResolving = DockerImageWorkspacePathService(),
        starter: DockerStarter = DockerStarter(),
        answerInterval: Duration = .seconds(2),
        startLimit: Duration = .seconds(120)
    ) {
        self.service = service
        self.connection = connection
        self.paths = paths
        self.starter = starter
        self.answerInterval = answerInterval
        self.startLimit = startLimit
    }

    // MARK: - Requests

    /// The container this task, or new work in this workspace, would get. The
    /// same checks as a launch, so that nothing is built for a container that
    /// may not run.
    static func request(
        for environment: WorkspaceExecutionEnvironment, workspace: Workspace, task: AgentTask?
    ) -> Result<Request, DockerExecutionPlanningError>? {
        guard environment.isContainerized else { return nil }
        // Never given anything managed after this, so it stays out of the store.
        let task = task ?? AgentTask(title: "Container", goal: "Container", workspace: workspace)
        let directory = TaskWorkspaceAccess(task: task).codeWorkingDirectory
        guard !directory.isEmpty else { return nil }
        let mounts = DockerExecutionPlanner.mountPlan(currentDirectory: directory, environment: environment, task: task)
        if let refusal = DockerExecutionPlanner.refusal(of: environment, mounts: mounts) { return .failure(refusal) }
        var mounted = environment
        mounted.mounts = mounts
        guard let specification = WorkspaceContainerSpecification(
            environment: mounted, currentDirectory: directory, taskID: task.id
        ) else { return nil }
        return .success(Request(environment: environment, specification: specification))
    }

    // MARK: - Work

    /// Asks Docker, and gets the image when it is missing. A failure stays
    /// until someone asks again with `retrying`, so opening a workspace does
    /// not repeat it.
    func ensure(_ request: Request, retrying: Bool = false) {
        let key = request.key
        // One that was stopped is still ending; the next one follows it.
        guard work[key]?.isCancelled != false else { return }
        if case .failed = states[key] {
            guard retrying else { return }
            states[key] = nil
        }
        start(request)
    }

    /// Builds the image although Docker has it, for changes the definition
    /// does not show, such as a list of packages the Dockerfile copies. Docker
    /// itself reuses every step that did not change.
    func rebuild(_ request: Request) {
        rebuilds.insert(request.key)
        start(request)
    }

    private func start(_ request: Request) {
        let key = request.key
        let previous = work[key]
        let token = UUID()
        tokens[key] = token
        // Cleared by the work itself, so that the next `ensure` after it ends
        // always starts again.
        work[key] = Task {
            await previous?.value
            await prepare(request)
            if tokens[key] == token {
                work[key] = nil
                tokens[key] = nil
            }
        }
    }

    /// Only asks, for a task that is not going to run now. A failure stays
    /// until someone asks again with `retrying`.
    func look(_ request: Request, retrying: Bool = false) {
        let key = request.key
        guard work[key] == nil else { return }
        if case .failed = states[key] {
            guard retrying else { return }
            states[key] = nil
        }
        Task {
            let found: State?
            switch await connection.connect() {
            case .failure(let error): found = .noDocker(error.trouble)
            case .success(let docker):
                if case .success(.some) = await service.imageID(of: request.specification, docker: docker) { found = .ready }
                else { found = nil }
            }
            // Work that started or failed meanwhile knows better.
            if work[key] == nil, !isFailed(states[key]) { states[key] = found }
        }
    }

    /// Opens Docker and waits until it answers, two minutes at most. The
    /// caller then asks for its container again.
    func startDocker() async {
        guard dockerStart != .starting else { return }
        dockerStart = .starting
        let deadline = ContinuousClock.now + startLimit
        // Opening it can take longer than the limit (colima waits for its
        // machine), so Docker is asked meanwhile. What was started goes on
        // after the limit: ending it halfway would only lose its work.
        let opening = opening ?? open()
        while ContinuousClock.now < deadline, !opening.hasFailed {
            if await answers(within: deadline - .now) {
                dockerStart = .idle
                return
            }
            let left = deadline - .now
            guard left > .zero, (try? await Task.sleep(for: min(answerInterval, left))) != nil else { break }
        }
        dockerStart = .failed
    }

    private func open() -> Opening {
        let opening = Opening()
        self.opening = opening
        Task {
            opening.hasFailed = !(await starter.start())
            self.opening = nil
        }
        return opening
    }

    /// One question to Docker, given up when the time is over: a daemon
    /// that is still starting can hold each question for many seconds.
    private func answers(within limit: Duration) async -> Bool {
        guard limit > .zero else { return false }
        let connection = connection
        let once = Once()
        return await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            let timer = Task { @MainActor in
                try? await Task.sleep(for: limit)
                once.finish(false, continuation)
            }
            Task { @MainActor in
                let answer = await connection.connect()
                timer.cancel()
                if case .success = answer { once.finish(true, continuation) } else { once.finish(false, continuation) }
            }
        }
    }

    @MainActor private final class Opening { var hasFailed = false }

    @MainActor private final class Once {
        private var isDone = false
        func finish(_ value: Bool, _ continuation: CheckedContinuation<Bool, Never>) {
            guard !isDone else { return }
            isDone = true
            continuation.resume(returning: value)
        }
    }

    /// Nobody waits for it any more. A task that needs the same image gets it
    /// itself.
    func stop(_ key: Key) { work[key]?.cancel() }

    func waitForWork(_ key: Key) async { await work[key]?.value }

    private func isFailed(_ state: State?) -> Bool {
        if case .failed = state { true } else { false }
    }

    private func prepare(_ request: Request) async {
        let key = request.key
        let docker: DockerRuntimeResolution
        switch await connection.connect() {
        case .failure(let error):
            states[key] = Task.isCancelled ? nil : .noDocker(error.trouble)
            return
        case .success(let found): docker = found
        }
        // It answers, however it was opened.
        if dockerStart == .failed { dockerStart = .idle }
        // Known to be ready since ASTRA opened: only whether it still is.
        if states[key] == .ready, !rebuilds.contains(key), let known = verified[key], !awaitsAnswer(request),
           case .success(known) = await service.imageID(of: request.specification, docker: docker) { return }
        switch await attempt(request, docker: docker) {
        case .success(let imageID):
            verified[key] = imageID
            rebuilds.remove(key)
            states[key] = .ready
        case .failure(.cancelled):
            rebuilds.remove(key)
            states[key] = nil
        case .failure(let problem):
            guard !Task.isCancelled else { rebuilds.remove(key); states[key] = nil; return }
            // Docker may have gone away in the middle, which is another
            // problem with another fix.
            if case .failure(let error) = await connection.connect() { states[key] = .noDocker(error.trouble) }
            else { states[key] = .failed(problem) }
            AppLogger.audit(.executionEnvironmentChanged, category: "ExecutionEnvironment", fields: [
                "result": "background_preparation_failed", "reason": problem.stopReason, "environment_id": key.environmentID
            ], level: .error)
        }
    }

    private func awaitsAnswer(_ request: Request) -> Bool {
        request.environment.awaitsImagePath && answers[request.key] == nil
    }

    private func attempt(
        _ request: Request, docker: DockerRuntimeResolution
    ) async -> Result<String, WorkspaceContainerProblem> {
        let key = request.key
        // A plain Dockerfile's image is asked for its folder below, which
        // finds a missing shell too.
        let saysPath = request.environment.kind == .dockerfile
        let outcome = await service.obtainImage(
            of: request.specification, docker: docker, checkingShell: !saysPath, rebuilding: rebuilds.contains(key)
        ) { [weak self] step in
            await self?.show(step, for: key)
        }
        switch outcome {
        case .failure(let problem): return .failure(problem)
        case .success(let imageID):
            guard saysPath else { return .success(imageID) }
            let image = request.specification.configuration.image
            // By its ID: the name can move to another image meanwhile.
            switch await paths.workspace(inImage: imageID) {
            case .folder(let path): answers[key] = ImageAnswer(imageID: imageID, workspacePath: path)
            case .noShell: return .failure(.noShell(DockerImagePreparationError.noShell(image).localizedDescription))
            case nil: return .failure(.docker("It could not start \(image) to look at it."))
            }
            return .success(imageID)
        }
    }

    private func show(_ step: WorkspaceContainerService.Step, for key: Key) {
        switch step {
        case .building, .buildingFeatures: states[key] = .building
        case .downloading: states[key] = .downloading
        default: break
        }
    }
}
