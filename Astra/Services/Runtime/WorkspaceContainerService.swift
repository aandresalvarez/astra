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
    /// The project has no yes for the credential this container would hold.
    case credentialRefused(String)
    /// The container the run used is gone, or is not the one it used.
    case containerMissing
    /// A service beside the container did not come up for a check.
    case serviceUnavailable(String)

    var errorDescription: String? {
        switch self {
        case .cancelled: return "Preparing the container was cancelled."
        case .imageUnavailable(let detail): return detail
        case .noShell(let message), .credentialRefused(let message): return message
        case .setupFailed(let command, let output):
            let reason = output.isEmpty ? "It printed nothing." : output
            return "The project's container setup did not finish. The command was:\n\n\(command)\n\n\(reason)"
        case .containerMissing:
            return "The container this run used is no longer in Docker, or does not match what the run recorded."
        case .serviceUnavailable(let service):
            return "A service this project needs did not start. \(service)"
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
        case .containerMissing: return "docker_container_missing"
        case .serviceUnavailable: return "docker_service_unavailable"
        case .credentialRefused: return ContainerCredentialTrustEvent.refusedStopReason
        }
    }
}

/// Makes the container a task's project commands run in ready to use, before
/// the provider starts.
///
/// Docker is asked for the state each time and nothing is stored here. The
/// labels on a container say what it was made from, so one that still matches
/// is started again and any other is replaced. A project's setup runs once in
/// the task's container when that is made, as dev container tools do, and the
/// container says in its own files that it finished. One whose setup failed or
/// was cut short is removed, so setup runs again.
struct WorkspaceContainerService: Sendable {
    /// A step worth telling the person about, because it can take minutes.
    enum Step: Equatable, Sendable {
        case building
        /// The dev container build tool at this path builds the image, with
        /// the definition's features in it.
        case buildingFeatures(tool: String)
        case downloading
        /// What the image's features ask of a container and do not get.
        case featureNeeds([ExecutionEnvironmentLeftOutItem])
        case settingUp
        /// The run may not write to the checkout, so setup that does fails.
        case setupSkipped
        /// A start command failed. The container is used all the same. `isNew`
        /// says that it is the container's first start.
        case startFailed(command: String, output: String, isNew: Bool)
        /// The start commands did not run, because a credential is connected.
        /// The project's setup and start commands, left out beside a credential.
        /// Those of a Compose project never run there: reading the project
        /// again, to see that they are its own, needs Docker.
        case startSkipped(commands: [String], fromCompose: Bool = false)
        /// The image has no such user.
        case userMissing(String)
        /// The image of a service beside the workspace's own is not on this Mac.
        case downloadingService(image: String)
        /// A service beside the workspace's own did not come up. The work
        /// goes on without it.
        case serviceFailed(service: String, detail: String)
    }

    /// How long a service that others wait for may take to call itself healthy.
    struct HealthWait: Equatable, Sendable {
        var checks = 90
        var interval: Duration = .seconds(1)
        /// No check begins after this long, however slow Docker's answers were.
        var limit: Duration = .seconds(90)
    }

    static let setupTimeout: TimeInterval = 30 * 60
    static let startCommandTimeout: TimeInterval = 5 * 60
    /// Creating and starting is quick, but Docker can be busy with a build.
    static let dockerTimeout: TimeInterval = 60

    var runner: any BinaryRunner = ProcessBinaryRunner()
    var healthWait = HealthWait()
    /// The dev container build tool, looked for outside the given workspace folder.
    var featureTool: @Sendable (String?) -> String? = { DevContainerBuildTool.locate(outside: $0) }

    /// `docker` must already name the local Docker the launch checked. `hold`
    /// is told of a container before anything in it can run, and again once
    /// Docker confirmed that it is gone. Gives the ID of the container's image.
    func prepare(
        _ specification: WorkspaceContainerSpecification,
        docker: DockerRuntimeResolution,
        hold: @escaping @Sendable (_ container: String, _ mayRun: Bool) async throws -> Void = { _, _ in },
        report: @escaping @Sendable (Step) async -> Void
    ) async -> Result<String, WorkspaceContainerProblem> {
        let preparation = Preparation(
            specification: specification, runner: runner, docker: docker, featureTool: featureTool,
            hold: hold, report: report, healthWait: healthWait
        )
        // The cleanup takes the same turn, so it never removes a container
        // between the look at it and its start.
        return await DockerImageBuildLock.shared.withLock(image: Self.containerLock(specification.containerName)) {
            () -> Result<String, WorkspaceContainerProblem> in
            do { return .success(try await preparation.run()) }
            catch let problem as WorkspaceContainerProblem { return .failure(problem) }
            catch { return .failure(.docker(error.localizedDescription)) }
        } ?? .failure(.cancelled)
    }
}

// MARK: - After the run

extension WorkspaceContainerService {
    /// Runs one command in the container a run already used, which is stopped
    /// by then. It is started as for the task's next message, and never made:
    /// one that is gone, or that was made from something else, is a failure.
    ///
    /// The command runs in the container's turn, so a cleanup cannot stop the
    /// container under it. The caller stops it afterwards.
    ///
    /// Services beside it are started again too, and like it never made or
    /// replaced: they hold the data the run worked with. The agent was told
    /// of one that did not come up; here the command would fail for it and
    /// look like a fault of the work, so it does not run.
    func runInExistingContainer(
        _ command: String,
        of specification: WorkspaceContainerSpecification,
        imageID: String,
        docker: DockerRuntimeResolution,
        timeout: TimeInterval,
        hold: @escaping @Sendable (_ container: String, _ mayRun: Bool) async throws -> Void
    ) async -> Result<RunResult, WorkspaceContainerProblem> {
        let troubles = PreparationTroubles()
        let preparation = Preparation(
            specification: specification, runner: runner, docker: docker, featureTool: featureTool,
            hold: hold, report: { await troubles.note($0) }, healthWait: healthWait, existingImageID: imageID
        )
        return await DockerImageBuildLock.shared.withLock(image: Self.containerLock(specification.containerName)) {
            await Self.outcome {
                try await preparation.run()
                if let service = await troubles.service { throw WorkspaceContainerProblem.serviceUnavailable(service) }
                var result = try await preparation.runCommand(command, timeout: timeout)
                if !result.isSuccess, let start = await troubles.startCommand {
                    result = RunResult(outcome: result.outcome, stdout: result.stdout, stderr: result.stderr + "\n" + start)
                }
                return result
            }
        } ?? .failure(.cancelled)
    }
}

/// What did not come up while a container was made ready for a check.
private actor PreparationTroubles {
    private(set) var service: String?
    private(set) var startCommand: String?

    func note(_ step: WorkspaceContainerService.Step) {
        switch step {
        case .serviceFailed(let name, let detail): service = service ?? "\(name): \(detail)"
        case .startFailed(let command, let output, _):
            startCommand = startCommand ?? "Before this check, the project's start command failed: \(command)\n\(output)"
        default: break
        }
    }
}

// MARK: - Without a task

extension WorkspaceContainerService {
    /// The image's ID when Docker has it, nil when not. Changes nothing.
    func imageID(
        of specification: WorkspaceContainerSpecification, docker: DockerRuntimeResolution
    ) async -> Result<String?, WorkspaceContainerProblem> {
        await Self.outcome { try await preparation(specification, docker: docker) { _ in }.inspectImage(specification.configuration.image)?.id }
    }

    /// Only the image, built or downloaded as a task would get it: before any
    /// task needs it, or for a launch that has to ask it something first.
    /// `checkingShell` also starts it once, without any folder, to see that a
    /// task could run commands in it. `rebuilding` builds it although Docker
    /// has it.
    func obtainImage(
        of specification: WorkspaceContainerSpecification,
        docker: DockerRuntimeResolution,
        checkingShell: Bool = false,
        rebuilding: Bool = false,
        report: @escaping @Sendable (Step) async -> Void = { _ in }
    ) async -> Result<String, WorkspaceContainerProblem> {
        let preparation = preparation(specification, docker: docker, report: report)
        return await Self.outcome {
            let image = try await preparation.image(rebuilding: rebuilding)
            if checkingShell { _ = try await preparation.usableUser(of: image) }
            return image.id
        }
    }

    private func preparation(
        _ specification: WorkspaceContainerSpecification, docker: DockerRuntimeResolution,
        report: @escaping @Sendable (Step) async -> Void
    ) -> Preparation {
        Preparation(
            specification: specification, runner: runner, docker: docker, featureTool: featureTool,
            hold: { _, _ in }, report: report
        )
    }

    private static func outcome<Value>(_ work: () async throws -> Value) async -> Result<Value, WorkspaceContainerProblem> {
        do { return .success(try await work()) }
        catch let problem as WorkspaceContainerProblem { return .failure(problem) }
        catch { return .failure(.docker(error.localizedDescription)) }
    }
}

private struct Preparation: Sendable {
    typealias Problem = WorkspaceContainerProblem
    typealias Label = WorkspaceContainerSpecification.Label

    let specification: WorkspaceContainerSpecification
    let runner: any BinaryRunner
    let docker: DockerRuntimeResolution
    let featureTool: @Sendable (String?) -> String?
    let hold: @Sendable (_ container: String, _ mayRun: Bool) async throws -> Void
    let report: @Sendable (WorkspaceContainerService.Step) async -> Void
    var healthWait = WorkspaceContainerService.HealthWait()
    /// Nothing is built, downloaded or made, for the task's own container or beside it.
    /// The image is the one the container has, whatever its name means now.
    var existingImageID: String?
    var usesOnlyExisting: Bool { existingImageID != nil }

    struct Image {
        var id: String
        var environment: [String: String]
        var user: String
        var needs: [ExecutionEnvironmentLeftOutItem] = []
    }

    @discardableResult
    func run() async throws -> String {
        let image = if let existingImageID { try await existingImage(existingImageID) } else { try await image() }
        if !image.needs.isEmpty { await report(.featureNeeds(image.needs)) }
        let name = specification.containerName
        let digest = specification.planDigest(imageID: image.id)
        let existing = try await container(name)
        // The label alone is not proof: an image committed from the container has it too.
        guard !usesOnlyExisting || (existing?.plan == digest && existing?.imageID == image.id) else { throw Problem.containerMissing }
        try await hold(name, true)
        // Before the task's own container: its setup may need the database.
        let companions = WorkspaceContainerCompanions(
            specification: specification, runner: runner, docker: docker, healthWait: healthWait,
            usesOnlyExisting: usesOnlyExisting, report: report
        )
        let made = try await companions.prepare()
        var isNew = true
        do {
            if let existing, existing.plan == digest {
                // The services can take minutes to download and come up, in
                // which the person can take back a yes. `create` asks for itself.
                if specification.networkName != nil { try await hold(name, true) }
                // Docker knows a network by its ID: the one of the last message is gone.
                try await companions.connect(name, alias: specification.networkAliases.first, after: made)
                if try await start(name, isRunning: existing.isRunning), try await isSetUp(name) { isNew = false }
            }
            if isNew {
                guard !usesOnlyExisting else { throw Problem.docker("The container this run used did not start again.") }
                if existing != nil { try await remove(name) }
                try await create(image: image, digest: digest)
            }
        } catch {
            // The container that failed is gone, and so is what was made or started for it.
            await companions.discard(made)
            throw error
        }
        try await runStartCommands(image: image, isNew: isNew)
        return image.id
    }

    /// Dev container tools go on when a start command fails, and so does this:
    /// such a script often ends in something only an editor or an add-on
    /// provides. Whoever is told decides whether it was said before.
    private func runStartCommands(image: Image, isNew: Bool) async throws {
        guard !specification.leavesOutProjectCommands else {
            return await report(.startSkipped(
                commands: (specification.createCommands + specification.startCommands).map(Self.line),
                fromCompose: specification.environment.composeService != nil
            ))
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

    /// The command's own answer, whatever it is. Docker's client also ends with
    /// an error when the container stopped, so Docker is asked which it was.
    func runCommand(_ command: String, timeout: TimeInterval) async throws -> RunResult {
        let name = specification.containerName
        let result = await runner.run(
            path: docker.executablePath,
            args: ["exec", "--workdir", specification.configuration.workdir, name, "sh", "-c", command],
            timeout: timeout, environment: docker.environment
        )
        switch result.outcome {
        case .cancelled: throw Problem.cancelled
        case .launchFailed(let reason): throw Problem.docker(reason)
        case .timedOut: return result
        case .exited where result.isSuccess: return result
        case .exited:
            guard try await container(name)?.isRunning == true else {
                throw Problem.docker("The container stopped before the command finished.")
            }
            return result
        }
    }

    // MARK: - Image

    private func existingImage(_ id: String) async throws -> Image {
        guard let image = try await inspectImage(id) else { throw Problem.containerMissing }
        return image
    }

    func image(rebuilding: Bool = false) async throws -> Image {
        let name = specification.configuration.image
        if !rebuilding, let image = try await inspectImage(name) { return image }
        let request = DockerImageBuildRequest(environment: specification.environment)
        if request?.matchesItsDefinition != false { await report(Self.step(for: request, tool: featureTool)) }
        // Tasks that need the same image wait for the first one's work.
        let outcome = await DockerImageBuildLock.shared.withLock(image: "container-image:\(name)") {
            () -> Result<Image, Problem> in
            do { return .success(try await obtainImage(name, rebuilding: rebuilding)) }
            catch let problem as Problem { return .failure(problem) }
            catch { return .failure(.docker(error.localizedDescription)) }
        }
        guard let outcome else { throw Problem.cancelled }
        return try outcome.get()
    }

    private static func step(
        for request: DockerImageBuildRequest?, tool: (String?) -> String?
    ) -> WorkspaceContainerService.Step {
        guard let request else { return .downloading }
        guard request.features != nil, let tool = tool(request.workspaceFolder) else { return .building }
        return .buildingFeatures(tool: tool)
    }

    private func obtainImage(_ name: String, rebuilding: Bool) async throws -> Image {
        if !rebuilding, let image = try await inspectImage(name) { return image }
        let resolve: @Sendable ([String: String]) -> DockerRuntimeResolution? = { [docker] _ in docker }
        if let request = DockerImageBuildRequest(environment: specification.environment) {
            guard request.matchesItsDefinition else {
                throw Problem.imageUnavailable(
                    "The image this task uses is no longer on this Mac, and the project's container files have changed since it was built. "
                        + "In the Environment box, move the task to the project's current container, then retry."
                )
            }
            let service = DockerImageBuildService(
                runner: runner, environment: docker.environment, resolveDockerRuntime: resolve, featureTool: featureTool
            )
            if case .failure(let error) = await service.buildImage(request) {
                throw error == .cancelled ? Problem.cancelled : .imageUnavailable(error.localizedDescription)
            }
        } else {
            let service = DockerImagePreparationService(runner: runner, environment: docker.environment, resolveDockerRuntime: resolve)
            switch await service.prepareImage(name) {
            case .success: break
            case .failure(.cancelled): throw Problem.cancelled
            case .failure(.noShell(let image)):
                throw Problem.noShell(DockerImagePreparationError.noShell(image).localizedDescription)
            case .failure(let error): throw Problem.imageUnavailable(error.localizedDescription)
            }
        }
        guard let image = try await inspectImage(name) else {
            throw Problem.imageUnavailable("Docker finished, but the image \(name) is not on this Mac. Try again.")
        }
        return image
    }

    func inspectImage(_ name: String) async throws -> Image? {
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
        return Image(
            id: image.id, environment: Dictionary(pairs) { _, last in last }, user: image.config?.user ?? "",
            needs: DevContainerImageMetadata.unmetNeeds(labels: image.config?.labels)
        )
    }

    // MARK: - Container

    private func container(_ name: String) async throws -> (plan: String, isRunning: Bool, imageID: String)? {
        let format = "{{.State.Running}}\t{{index .Config.Labels \"\(Label.plan)\"}}\t{{.Image}}"
        let result = try await run(["container", "inspect", "--format", format, name], timeout: 10)
        guard result.isSuccess else {
            let lower = result.stderr.lowercased()
            guard lower.contains("no such container") || lower.contains("no such object") else {
                throw Problem.docker(Self.lastLine(result))
            }
            return nil
        }
        let fields = result.stdout.trimmingCharacters(in: .newlines).components(separatedBy: "\t")
        return (fields.count > 1 ? fields[1] : "", fields[0] == "true", fields.count > 2 ? fields[2] : "")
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

    /// The checkout's turn covers the setup too: two tasks of one checkout must
    /// not install into the same volumes at once.
    private func create(image: Image, digest: String) async throws {
        let user = try await usableUser(of: image)
        try await withCheckout {
            // Asked again: the image and the wait for this turn can take
            // minutes, in which the person can take back a yes.
            try await hold(specification.containerName, true)
            do {
                try await createMissingVolumes()
                var labels = specification.labels
                labels[Label.task] = specification.configuration.taskID
                labels[Label.plan] = digest
                try await make(specification, from: image.id, image: image, user: user, labels: labels)
                try await shareWithUser(user ?? image.user, credentials: !specification.environment.effectiveCredentialProjections.isEmpty,
                                        in: specification.containerName)
                try await setUp(image: image)
            } catch {
                // A later run must not find one whose setup failed. Removed
                // before the checkout's next task has its turn: what a failed
                // or cancelled setup left at work would share its volumes.
                await discard(specification.containerName)
                throw error
            }
        }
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
        for key in configuration.unsetProjectEnvironment where configuration.containerEnvironment[key] == nil
            && configuration.projectEnvironment[key] == nil { environment.removeValue(forKey: key) }
        for (key, value) in configuration.containerEnvironment where key != "PATH" { environment[key] = value }
        let result = try await run(DockerWorkspaceContainerStart.createArguments(
            configuration: configuration, imagePATH: image.environment["PATH"], user: user,
            volumes: specification.volumes, labels: labels, networkAliases: specification.networkAliases
        ), environment: environment)
        guard result.isSuccess else { throw Problem.docker(Self.lastLine(result)) }
        let started = try await run(["start", configuration.containerName])
        guard started.isSuccess else { throw Problem.docker(Self.lastLine(started)) }
    }

    /// The user to run as, once the image is known to have both the user and a
    /// shell. Nil runs as the image's own.
    func usableUser(of image: Image) async throws -> String? {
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

    /// Docker keeps a volume while any container has it, so one that is missing
    /// has no container of this checkout that was set up with it.
    private func createMissingVolumes() async throws {
        var missing: [DockerWorkspaceContainerStart.Volume] = []
        for volume in specification.volumes {
            let found = try await run(["volume", "inspect", "--format", "{{.Name}}", volume.name], timeout: 10)
            if found.isSuccess { continue }
            guard found.stderr.lowercased().contains("no such volume") else { throw Problem.docker(Self.lastLine(found)) }
            missing.append(volume)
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

    /// Runs the project's setup in the container just made, and has it say so.
    /// A run that may not write to the checkout goes on when setup fails: a
    /// run that may gets another container, and so the whole setup.
    private func setUp(image: Image) async throws {
        let name = specification.containerName
        // Beside a credential the project's commands are left to the work,
        // and `runStartCommands` says so.
        if !specification.createCommands.isEmpty, !specification.leavesOutProjectCommands {
            await report(.settingUp)
            do {
                try await runCommands(specification.createCommands, in: name, image: image, timeout: WorkspaceContainerService.setupTimeout)
            } catch Problem.setupFailed where specification.isCheckoutReadOnly {
                // A command that ran out of time, or what it started, can still
                // be at work in the container. The checkout's next task must
                // not meet it in the volumes they share.
                guard try await start(name, isRunning: true) else {
                    throw Problem.docker("Docker did not restart the container after its setup was cut short.")
                }
                await report(.setupSkipped)
            }
        }
        // Also with no setup to run: what came before has to have finished too.
        let marked = try await run(["exec", "--user", "0", name, "sh", "-c", ": > \(WorkspaceContainerService.setupMarker)"])
        guard marked.isSuccess else { throw Problem.docker(Self.lastLine(marked)) }
    }

    /// False for a container that was left in the middle of being made or
    /// set up, as after a quit.
    /// It says which: a Docker that did not answer is not a "no", and a
    /// container that is ready is not thrown away for it.
    private func isSetUp(_ name: String) async throws -> Bool {
        let result = try await run(["exec", "--user", "0", name, "sh", "-c", WorkspaceContainerService.setupProbe])
        switch result.stdout.trimmingCharacters(in: .whitespacesAndNewlines) {
        case "ready" where result.isSuccess: return true
        case "unfinished" where result.isSuccess: return false
        default: throw Problem.docker(Self.lastLine(result))
        }
    }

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

    /// Also after a cancellation, which would otherwise stop the removal too.
    /// False when Docker did not confirm it.
    @discardableResult
    private func discard(_ container: String) async -> Bool {
        await Task.detached {
            guard let result = try? await run(["rm", "-f", "-v", container]) else { return false }
            return result.isSuccess || result.stderr.lowercased().contains("no such container")
        }.value
    }

    private static func line(_ command: ExecutionEnvironmentSetupCommand) -> String { WorkspaceContainerSpecification.line(command) }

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
                let output = WorkspaceContainerService.tail(result.stdout + "\n" + result.stderr)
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
}

extension WorkspaceContainerService {
    /// A container whose setup finished has this file. It is the container's
    /// own, so it goes when the container does.
    static let setupMarker = "/.astra-setup-done"
    static let setupProbe = "[ -e \(setupMarker) ] && echo ready || echo unfinished"
    static func containerLock(_ name: String) -> String { "container:\(name)" }

    /// The end of a command's output is where it says what went wrong.
    static func tail(_ text: String, lines: Int = 30, characters: Int = 3_000) -> String {
        let kept = text.split(whereSeparator: \.isNewline).suffix(lines).joined(separator: "\n")
        return String(kept.suffix(characters)).trimmingCharacters(in: .whitespacesAndNewlines)
    }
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
