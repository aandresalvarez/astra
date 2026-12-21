import Foundation
import ASTRACore
import WorkspaceToolSupport

/// Why a task's container could not be made ready, in words for the person.
enum WorkspaceContainerProblem: LocalizedError, Equatable, Sendable {
    case cancelled
    case imageUnavailable(String)
    case noShell(String)
    case setupFailed(command: String, output: String)
    case docker(String)

    var errorDescription: String? {
        switch self {
        case .cancelled: return "Preparing the container was cancelled."
        case .imageUnavailable(let detail): return detail
        case .noShell(let message): return message
        case .setupFailed(let command, let output):
            let reason = output.isEmpty ? "It printed nothing." : output
            return "The project's container setup did not finish. The command was:\n\n\(command)\n\n\(reason)"
        case .docker(let detail):
            return "Docker could not start the project's container. \(detail.isEmpty ? "It gave no reason." : detail)"
        }
    }

    var stopReason: String {
        switch self {
        case .cancelled: return "cancelled"
        case .imageUnavailable: return "docker_image_unavailable"
        // The prefix makes them final: there is nothing for the person to
        // approve, so the task fails and can be retried.
        case .noShell: return "docker_image_without_shell"
        case .setupFailed: return "docker_container_setup_failed"
        case .docker: return "docker_container_start_failed"
        }
    }
}

/// Makes the container a task's project commands run in ready to use, before
/// the provider starts.
///
/// Docker is asked for the state each time and nothing is stored here. The
/// labels on a container say what it was made from, so one that still matches
/// is started again and any other is replaced. A project's setup runs in a
/// container of its own whose result is kept as an image, so it runs once for
/// a checkout: a new task, or a run with other folders attached, starts from
/// that image. A setup that failed leaves no image and so runs again.
struct WorkspaceContainerService: Sendable {
    /// A step worth telling the person about, because it can take minutes.
    enum Step: Equatable, Sendable {
        case building
        case downloading
        case settingUp
        /// The run may not write to the checkout, so setup that does fails.
        case setupSkipped
        /// A start command failed. The container is used all the same. `isNew`
        /// says that it is the container's first start.
        case startFailed(command: String, output: String, isNew: Bool)
        /// The start commands did not run, because a credential is connected.
        case startSkipped(commands: [String])
        /// The image has no such user.
        case userMissing(String)
    }

    static let setupTimeout: TimeInterval = 30 * 60
    static let startCommandTimeout: TimeInterval = 5 * 60
    /// Creating and starting is quick, but Docker can be busy with a build.
    static let dockerTimeout: TimeInterval = 60

    var runner: any BinaryRunner = ProcessBinaryRunner()

    /// `docker` must already name the local Docker the launch checked. `hold`
    /// is told of a container before anything in it can run, and again once
    /// Docker confirmed that it is gone.
    func prepare(
        _ specification: WorkspaceContainerSpecification,
        docker: DockerRuntimeResolution,
        hold: @escaping @Sendable (_ container: String, _ mayRun: Bool) async throws -> Void = { _, _ in },
        report: @escaping @Sendable (Step) async -> Void
    ) async -> Result<Void, WorkspaceContainerProblem> {
        let preparation = Preparation(specification: specification, runner: runner, docker: docker, hold: hold, report: report)
        // The cleanup takes the same turn, so it never removes a container
        // between the look at it and its start.
        return await DockerImageBuildLock.shared.withLock(image: Self.containerLock(specification.containerName)) {
            () -> Result<Void, WorkspaceContainerProblem> in
            do { return .success(try await preparation.run()) }
            catch let problem as WorkspaceContainerProblem { return .failure(problem) }
            catch { return .failure(.docker(error.localizedDescription)) }
        } ?? .failure(.cancelled)
    }
}

private struct Preparation: Sendable {
    typealias Problem = WorkspaceContainerProblem
    typealias Label = WorkspaceContainerSpecification.Label

    let specification: WorkspaceContainerSpecification
    let runner: any BinaryRunner
    let docker: DockerRuntimeResolution
    let hold: @Sendable (_ container: String, _ mayRun: Bool) async throws -> Void
    let report: @Sendable (WorkspaceContainerService.Step) async -> Void

    private struct Image {
        var id: String
        var environment: [String: String]
        var user: String
    }

    func run() async throws {
        let image = try await image()
        let name = specification.containerName
        let digest = specification.planDigest(imageID: image.id)
        let existing = try await container(name)
        try await hold(name, true)
        if let existing, existing.plan == digest, try await start(name, isRunning: existing.isRunning) {
            return try await runStartCommands(image: image, isNew: false)
        }
        if existing != nil { try await remove(name) }
        do {
            try await create(image: image, digest: digest)
        } catch {
            // Its label already says what it was made from, so a later run
            // would take a half-made one for finished.
            await discard(name)
            throw error
        }
        try await runStartCommands(image: image, isNew: true)
    }

    /// Dev container tools go on when a start command fails, and so does this:
    /// such a script often ends in something only an editor or an add-on
    /// provides. Whoever is told decides whether it was said before.
    private func runStartCommands(image: Image, isNew: Bool) async throws {
        guard !WorkspaceContainerSpecification.leavesOutStartCommands(specification.environment) else {
            return await report(.startSkipped(commands: specification.startCommands.map(Self.line)))
        }
        for command in specification.startCommands {
            do {
                try await runCommands([command], in: specification.containerName, image: image,
                                      timeout: WorkspaceContainerService.startCommandTimeout)
            } catch Problem.setupFailed(let command, let output) {
                await report(.startFailed(command: command, output: output, isNew: isNew))
            }
        }
    }

    // MARK: - Image

    private func image() async throws -> Image {
        let name = specification.configuration.image
        if let image = try await inspectImage(name) { return image }
        let request = DockerImageBuildRequest(environment: specification.environment)
        if request?.matchesItsDefinition != false { await report(request == nil ? .downloading : .building) }
        // Tasks that need the same image wait for the first one's work.
        let outcome = await DockerImageBuildLock.shared.withLock(image: "container-image:\(name)") {
            () -> Result<Image, Problem> in
            do { return .success(try await obtainImage(name)) }
            catch let problem as Problem { return .failure(problem) }
            catch { return .failure(.docker(error.localizedDescription)) }
        }
        guard let outcome else { throw Problem.cancelled }
        return try outcome.get()
    }

    private func obtainImage(_ name: String) async throws -> Image {
        if let image = try await inspectImage(name) { return image }
        let resolve: @Sendable ([String: String]) -> DockerRuntimeResolution? = { [docker] _ in docker }
        if let request = DockerImageBuildRequest(environment: specification.environment) {
            guard request.matchesItsDefinition else {
                throw Problem.imageUnavailable(
                    "The image this task uses is no longer on this Mac, and the project's container files have changed since it was built. "
                        + "In the Environment box, move the task to the project's current container, then retry."
                )
            }
            let service = DockerImageBuildService(runner: runner, environment: docker.environment, resolveDockerRuntime: resolve)
            if case .failure(let error) = await service.buildImage(request) {
                throw error == .cancelled ? Problem.cancelled : .imageUnavailable(error.localizedDescription)
            }
        } else {
            let service = DockerImagePreparationService(runner: runner, environment: docker.environment, resolveDockerRuntime: resolve)
            if case .failure(let error) = await service.prepareImage(name) {
                throw error == .cancelled ? Problem.cancelled : .imageUnavailable(error.localizedDescription)
            }
        }
        guard let image = try await inspectImage(name) else {
            throw Problem.imageUnavailable("Docker finished, but the image \(name) is not on this Mac. Try again.")
        }
        return image
    }

    private func inspectImage(_ name: String) async throws -> Image? {
        let result = try await run(WorkspaceContainerImageDescription.arguments(image: name), timeout: 10)
        guard result.isSuccess else {
            guard DockerImageInventoryService.reportsMissingImage(result.stderr) else { throw Problem.docker(Self.lastLine(result)) }
            return nil
        }
        guard let image = WorkspaceContainerImageDescription(result.stdout), !image.id.isEmpty else {
            throw Problem.docker("It did not describe the image \(name).")
        }
        let pairs = (image.config?.environment ?? []).compactMap { line -> (String, String)? in
            guard let equals = line.firstIndex(of: "=") else { return nil }
            return (String(line[..<equals]), String(line[line.index(after: equals)...]))
        }
        return Image(id: image.id, environment: Dictionary(pairs) { _, last in last }, user: image.config?.user ?? "")
    }

    // MARK: - Container

    private func container(_ name: String) async throws -> (plan: String, isRunning: Bool)? {
        let result = try await run(
            ["container", "inspect", "--format", "{{.State.Running}}\t{{index .Config.Labels \"\(Label.plan)\"}}", name], timeout: 10
        )
        guard result.isSuccess else {
            let lower = result.stderr.lowercased()
            guard lower.contains("no such container") || lower.contains("no such object") else {
                throw Problem.docker(Self.lastLine(result))
            }
            return nil
        }
        let fields = result.stdout.trimmingCharacters(in: .newlines).components(separatedBy: "\t")
        return (fields.count > 1 ? fields[1] : "", fields[0] == "true")
    }

    /// False when Docker cannot start it, for example because a folder it had
    /// is gone. One left running by a run that was cut short starts afresh.
    private func start(_ name: String, isRunning: Bool) async throws -> Bool {
        try await run(isRunning ? ["restart", "--time", "5", name] : ["start", name]).isSuccess
    }

    private func remove(_ name: String) async throws {
        let result = try await run(["rm", "-f", "-v", name])
        guard result.isSuccess || result.stderr.lowercased().contains("no such container") else {
            throw Problem.docker(Self.lastLine(result))
        }
    }

    private func create(image: Image, digest: String) async throws {
        let user = try await usableUser(of: image)
        var base = image.id
        if specification.createCommands.isEmpty {
            try await withCheckout { try await createMissingVolumes() }
        } else {
            base = try await setUp(image: image, user: user) ?? image.id
        }
        var labels = specification.labels
        labels[Label.task] = specification.configuration.taskID
        labels[Label.plan] = digest
        try await make(specification, from: base, image: image, user: user, labels: labels)
        try await shareWithUser(user ?? image.user, credentials: !specification.environment.effectiveCredentialProjections.isEmpty,
                                in: specification.containerName)
    }

    private func make(
        _ specification: WorkspaceContainerSpecification,
        from base: String,
        image: Image,
        user: String?,
        labels: [String: String]
    ) async throws {
        var configuration = specification.configuration
        configuration.image = base
        configuration.projectEnvironment = configuration.projectEnvironment.mapValues {
            DevContainerVariables.expandingContainerValues(in: $0, image: image.environment)
        }
        var environment = docker.environment
        for (key, value) in configuration.containerEnvironment where key != "PATH" { environment[key] = value }
        let result = try await run(DockerWorkspaceContainerStart.createArguments(
            configuration: configuration, imagePATH: image.environment["PATH"], user: user,
            volumes: specification.volumes, hidden: specification.hiddenPaths, labels: labels
        ), environment: environment)
        guard result.isSuccess else { throw Problem.docker(Self.lastLine(result)) }
        let started = try await run(["start", configuration.containerName])
        guard started.isSuccess else { throw Problem.docker(Self.lastLine(started)) }
    }

    /// The user to run as, once the image is known to have both the user and a
    /// shell. Nil runs as the image's own.
    private func usableUser(of image: Image) async throws -> String? {
        let name = specification.configuration.image
        func probe(_ user: String?) async throws -> RunResult {
            try await run(DockerWorkspaceContainerStart.shellProbeArguments(image: image.id, user: user))
        }
        var user = specification.environment.user
        var result = try await probe(user)
        if let missing = user, !result.isSuccess, Self.reportsMissingUser(result.stderr) {
            await report(.userMissing(missing))
            user = nil
            result = try await probe(nil)
        }
        guard !result.isSuccess else { return user }
        if let message = DockerWorkspaceContainerStart.failureMessage(stderr: result.stderr, image: name) {
            throw Problem.noShell(message)
        }
        throw Problem.docker(Self.lastLine(result))
    }

    private static func reportsMissingUser(_ text: String) -> Bool {
        let lower = text.lowercased()
        return lower.contains("unable to find user") || lower.contains("no matching entries in passwd")
            || lower.contains("no matching entries in group") || lower.contains("unable to find group")
    }

    /// A volume that has to be made again is empty, whatever a finished setup's
    /// image says. The images of the checkout go first, so that a run cut short
    /// between the two leaves a setup that runs again.
    private func createMissingVolumes() async throws {
        var missing: [DockerWorkspaceContainerStart.Volume] = []
        for volume in specification.volumes {
            let found = try await run(["volume", "inspect", "--format", "{{.Name}}", volume.name], timeout: 10)
            if found.isSuccess { continue }
            guard found.stderr.lowercased().contains("no such volume") else { throw Problem.docker(Self.lastLine(found)) }
            missing.append(volume)
        }
        guard !missing.isEmpty else { return }
        for tag in try await setupsOfCheckout() {
            let untagged = try await run(["image", "rm", "-f", tag])
            guard untagged.isSuccess || DockerImageInventoryService.reportsMissingImage(untagged.stderr) else {
                throw Problem.docker(Self.lastLine(untagged))
            }
        }
        for volume in missing {
            var arguments = ["volume", "create"]
            for (key, value) in specification.labels.sorted(by: { $0.key < $1.key }) { arguments += ["--label", "\(key)=\(value)"] }
            let result = try await run(arguments + [volume.name])
            guard result.isSuccess else { throw Problem.docker(Self.lastLine(result)) }
        }
    }

    /// Docker gives an empty volume to root, and an image can close root's
    /// home, where credentials are mounted, to everyone else.
    private func shareWithUser(
        _ user: String, credentials: Bool, in container: String
    ) async throws {
        guard !["", "0", "root"].contains(user.split(separator: ":").first.map(String.init) ?? "") else { return }
        if !specification.volumes.isEmpty {
            let result = try await run(
                ["exec", "--user", "0", container, "chown", user] + specification.volumes.map(\.containerPath)
            )
            guard result.isSuccess else { throw Problem.docker(Self.lastLine(result)) }
        }
        if credentials {
            _ = try await run(["exec", "--user", "0", container, "chmod", "o+x", "/root", "/root/.config"])
        }
    }

    // MARK: - Setup

    /// The image that holds the project's finished setup, made now if there is
    /// none. Nil when the run may not write to the checkout and setup failed.
    private func setUp(image: Image, user: String?) async throws -> String? {
        let key = specification.setupKey(imageID: image.id)
        return try await withCheckout {
            // The cleanup knows a setup's container by its key alone.
            try await locked(WorkspaceContainerService.setupLock(key)) {
                try await setUpLocked(image: image, user: user, key: key)
            }
        }
    }

    /// Two tasks of one checkout must not install into the same volumes at
    /// once, also when their setups differ. With the same one, the second task
    /// finds the first one's result.
    private func withCheckout<Value: Sendable>(_ work: @escaping @Sendable () async throws -> Value) async throws -> Value {
        try await locked("container-checkout:\(specification.app):\(specification.checkoutPath)", work)
    }

    private func locked<Value: Sendable>(_ name: String, _ work: @escaping @Sendable () async throws -> Value) async throws -> Value {
        let outcome = await DockerImageBuildLock.shared.withLock(image: name) { () -> Result<Value, Problem> in
            do { return .success(try await work()) }
            catch let problem as Problem { return .failure(problem) }
            catch { return .failure(.docker(error.localizedDescription)) }
        }
        guard let outcome else { throw Problem.cancelled }
        return try outcome.get()
    }

    private func setUpLocked(image: Image, user: String?, key: String) async throws -> String? {
        // What a setup did without writing to the checkout is kept apart, so
        // that it never passes for the whole of it.
        let complete = "\(WorkspaceContainerService.setupRepository):\(key)"
        let partial = complete + "-read-only"
        let isPartial = specification.isCheckoutReadOnly
        try await createMissingVolumes()
        for tag in isPartial ? [complete, partial] : [complete] {
            if let ready = try await inspectImage(tag) { return ready.id }
        }
        await report(.settingUp)
        let tag = isPartial ? partial : complete
        let name = WorkspaceContainerService.setupContainerName(key)
        try await remove(name)
        var labels = specification.labels
        labels[Label.setup] = key
        try await hold(name, true)
        let saved: String
        do {
            try await make(specification.forSetup(name: name), from: image.id, image: image, user: user, labels: labels)
            try await shareWithUser(user ?? image.user, credentials: false, in: name)
            try await runCommands(specification.createCommands, in: name, image: image, timeout: WorkspaceContainerService.setupTimeout)
            // Without a name until its container is gone, so no other task
            // starts from it while the setup can still change the volumes.
            let commit = try await run(["commit", name], timeout: WorkspaceContainerService.setupTimeout)
            saved = commit.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            guard commit.isSuccess, !saved.isEmpty else { throw Problem.docker(Self.lastLine(commit)) }
        } catch {
            let isGone = await discard(name)
            if isGone { try await hold(name, false) }
            if isGone, isPartial, case Problem.setupFailed = error {
                await report(.setupSkipped)
                return nil
            }
            throw error
        }
        // What a setup left running can still write to the checkout, and no
        // provider's stop would cover it.
        guard await discard(name) else { throw Problem.docker("It did not confirm that the setup's container is gone.") }
        try await hold(name, false)
        let tagged = try await run(["tag", saved, tag])
        guard tagged.isSuccess else { throw Problem.docker(Self.lastLine(tagged)) }
        if !isPartial { await removeEarlierSetups(keeping: tag) }
        return try await inspectImage(tag)?.id
    }

    /// Also after a cancellation, which would otherwise stop the removal too.
    /// False when Docker did not confirm it.
    @discardableResult
    private func discard(_ container: String) async -> Bool {
        await Task.detached {
            guard let result = try? await run(["rm", "-f", "-v", container]) else { return false }
            return result.isSuccess || result.stderr.lowercased().contains("no such container")
        }.value
    }

    private func setupsOfCheckout() async throws -> [String] {
        let listed = try await run([
            "image", "ls", "--format", "{{.Repository}}:{{.Tag}}",
            "--filter", "label=\(Label.app)=\(specification.app)", "--filter", "label=\(Label.checkout)=\(specification.checkoutPath)",
            WorkspaceContainerService.setupRepository
        ])
        guard listed.isSuccess else { throw Problem.docker(Self.lastLine(listed)) }
        return listed.stdout.split(whereSeparator: \.isNewline).map(String.init)
            .filter { $0.hasPrefix(WorkspaceContainerService.setupRepository + ":") && !$0.hasSuffix(":<none>") }
    }

    /// A changed definition leaves the earlier setup of the same checkout
    /// behind. Docker refuses to remove one a container still uses.
    private func removeEarlierSetups(keeping tag: String) async {
        for other in (try? await setupsOfCheckout()) ?? [] where other != tag {
            _ = try? await run(["image", "rm", other])
        }
    }

    /// As the definition wrote it.
    private static func line(_ command: ExecutionEnvironmentSetupCommand) -> String {
        command.arguments.starts(with: ["/bin/sh", "-c"]) && command.arguments.count == 3
            ? command.arguments[2] : command.arguments.joined(separator: " ")
    }

    private func runCommands(
        _ commands: [ExecutionEnvironmentSetupCommand], in container: String, image: Image, timeout: TimeInterval
    ) async throws {
        for command in commands {
            let arguments = command.arguments.map {
                DevContainerVariables.expandingContainerValues(in: $0, image: image.environment)
            }
            let result = await runner.run(
                path: docker.executablePath,
                args: ["exec", "--workdir", specification.setupDirectory, container] + arguments,
                timeout: timeout, environment: docker.environment
            )
            switch result.outcome {
            case .cancelled: throw Problem.cancelled
            case .launchFailed(let reason): throw Problem.docker(reason)
            case .exited where result.isSuccess: continue
            case .exited, .timedOut:
                let output = Self.tail(result.stdout + "\n" + result.stderr)
                throw Problem.setupFailed(
                    command: Self.line(command),
                    output: result.timedOut ? "It did not finish in \(Int(timeout / 60)) minutes.\n\(output)" : output
                )
            }
        }
    }

    // MARK: - Docker

    private func run(
        _ arguments: [String],
        timeout: TimeInterval = WorkspaceContainerService.dockerTimeout,
        environment: [String: String]? = nil
    ) async throws -> RunResult {
        let result = await runner.run(
            path: docker.executablePath, args: arguments, timeout: timeout, environment: environment ?? docker.environment
        )
        switch result.outcome {
        case .exited: return result
        case .cancelled: throw Problem.cancelled
        case .timedOut: throw Problem.docker("It did not answer in time.")
        case .launchFailed(let reason): throw Problem.docker(reason)
        }
    }

    private static func lastLine(_ result: RunResult) -> String {
        DockerImagePreparationService.lastLine(result.stderr.isEmpty ? result.stdout : result.stderr)
    }

    /// The end of a command's output is where it says what went wrong.
    static func tail(_ text: String, lines: Int = 30, characters: Int = 3_000) -> String {
        let kept = text.split(whereSeparator: \.isNewline).suffix(lines).joined(separator: "\n")
        return String(kept.suffix(characters)).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

extension WorkspaceContainerService {
    /// The name of every image that holds a finished setup.
    static let setupRepository = "astra-setup"
    static func setupLock(_ key: String) -> String { "container-setup:\(key)" }
    static func setupContainerName(_ key: String) -> String { "astra-setup-\(key)" }
    static func containerLock(_ name: String) -> String { "container:\(name)" }
}

/// What `docker image inspect` says about an image. The whole answer is read
/// rather than single fields, because Docker leaves out what an image does not
/// set, and asking for a field that is left out is an error.
struct WorkspaceContainerImageDescription: Decodable {
    struct Config: Decodable {
        var user: String?
        var environment: [String]?
        var labels: [String: String]?

        enum CodingKeys: String, CodingKey { case user = "User", environment = "Env", labels = "Labels" }
    }

    var id: String
    var tags: [String]?
    var config: Config?

    enum CodingKeys: String, CodingKey { case id = "Id", tags = "RepoTags", config = "Config" }

    static func arguments(image: String) -> [String] { ["image", "inspect", "--format", "{{json .}}", image] }

    init?(_ output: String) {
        guard let decoded = try? JSONDecoder().decode(Self.self, from: Data(output.utf8)) else { return nil }
        self = decoded
    }
}
