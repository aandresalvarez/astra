import Foundation
import ASTRACore
import WorkspaceToolSupport

// The services a Compose project runs beside the workspace's own, such as a
// database. Each is a container ASTRA makes, on a network that belongs to the
// task, under these rules:
// - It gets its image, command, variables and volumes of its own. No folder of
//   this Mac and no credential is ever given to it, so nothing it does can
//   change the checkout.
// - Nothing about it is stored. Its container is found again by its name and
//   by the digest in its label, as the task's own container is, and the
//   network by its name.
// - It lives as long as the task's container does: started with it, stopped
//   with it, removed with it.
// - The network is there only while the task's containers run. Docker has
//   room for about thirty networks, and a task that waits for its next
//   message must not hold one. Docker remembers a network by its ID, so a
//   stopped container is connected again to the one made for the next run.

extension WorkspaceContainerSpecification {
    enum CompanionLabel {
        /// The task's own container, by name.
        static let owner = "com.coral.astra.companion-of"
        static let service = "com.coral.astra.service"
    }

    /// The services to start, in order. One whose saved description could
    /// change what `docker create` means is not started: a saved environment
    /// may have come with an imported workspace.
    static func companions(of environment: WorkspaceExecutionEnvironment) -> [ExecutionEnvironmentCompanionService] {
        (environment.companionServices ?? []).filter { service in
            isServiceName(service.name) && DockerExecutionPlanner.isSafeDockerImageReference(service.image)
                && (service.volumePaths ?? []).allSatisfy { $0.hasPrefix("/") && !$0.contains(":") && !$0.contains(",") }
        }
    }

    var companions: [ExecutionEnvironmentCompanionService] { Self.companions(of: environment) }

    /// The task's own network, when its project has services beside the
    /// workspace's own. Containers of other tasks are not on it.
    var networkName: String? { companions.isEmpty ? nil : Self.networkName(for: containerName) }

    static func networkName(for containerName: String) -> String { containerName + "-net" }

    /// The name the other services know the workspace's container by.
    var networkAliases: [String] {
        guard networkName != nil, let service = environment.composeService, Self.isServiceName(service) else { return [] }
        return [service]
    }

    func companionName(_ service: String) -> String { "\(containerName).\(service)" }

    static func isServiceName(_ name: String) -> Bool {
        name.range(of: #"^[A-Za-z0-9][A-Za-z0-9_.-]*$"#, options: .regularExpression) != nil
    }

    /// `docker create` for one service. Every value from the project follows
    /// an option that takes a value, or the image, so none is read as an
    /// option of its own.
    func companionCreateArguments(
        _ service: ExecutionEnvironmentCompanionService, imageID: String, labels: [String: String] = [:]
    ) -> [String] {
        var args = ["create", "--name", companionName(service.name)]
        for key in labels.keys.sorted() { args += ["--label", "\(key)=\(labels[key] ?? "")"] }
        args += ["--network", networkName ?? "bridge", "--network-alias", service.name]
        if let user = service.user, !user.isEmpty { args += ["--user", user] }
        if let directory = service.workingDirectory, !directory.isEmpty { args += ["--workdir", directory] }
        // A volume with no name belongs to the container and goes with it.
        for path in service.volumePaths ?? [] { args += ["--volume", path] }
        let variables = service.variables ?? [:]
        for key in variables.keys.sorted() { args += ["--env", "\(key)=\(variables[key] ?? "")"] }
        for key in Self.removedVariables(of: service) { args += ["--env", key] }
        if let check = service.healthCheck, check.command.isEmpty {
            args.append("--no-healthcheck")
        } else if let check = service.healthCheck {
            args += ["--health-cmd", check.command]
            if let interval = check.interval { args += ["--health-interval", "\(interval)s"] }
            if let timeout = check.timeout { args += ["--health-timeout", "\(timeout)s"] }
            if let retries = check.retries { args += ["--health-retries", String(retries)] }
            if let start = check.startPeriod { args += ["--health-start-period", "\(start)s"] }
        }
        if service.usesInit == true { args.append("--init") }
        var command = service.command ?? []
        if let entrypoint = service.entrypoint {
            // Docker takes one word here; the rest goes in front of the command.
            args += ["--entrypoint", entrypoint.first ?? ""]
            command = Array(entrypoint.dropFirst()) + command
        }
        return args + [imageID] + command
    }

    /// The image's variables a service's container is made without.
    static func removedVariables(of service: ExecutionEnvironmentCompanionService) -> [String] {
        DockerWorkspaceContainerStart.removableVariables(service.unsetVariables ?? []).filter { service.variables?[$0] == nil }
    }

    /// What a service's container is made from. Another value means another
    /// container; the task's own container can change without it.
    func companionPlanDigest(_ service: ExecutionEnvironmentCompanionService, imageID: String) -> String {
        Self.digest(companionCreateArguments(service, imageID: imageID))
    }

    func companionLabels(_ service: ExecutionEnvironmentCompanionService, imageID: String) -> [String: String] {
        [
            Label.app: app, Label.task: configuration.taskID, Label.checkout: checkoutPath,
            Label.plan: companionPlanDigest(service, imageID: imageID),
            CompanionLabel.owner: containerName, CompanionLabel.service: service.name
        ]
    }

    var networkLabels: [String: String] { [Label.app: app, Label.task: configuration.taskID] }
}

/// Makes the services beside a task's container ready, before that container
/// starts.
struct WorkspaceContainerCompanions: Sendable {
    typealias Problem = WorkspaceContainerProblem
    typealias CompanionLabel = WorkspaceContainerSpecification.CompanionLabel

    /// What one preparation made or started, so that it can take it back.
    struct Made: Equatable, Sendable {
        var containers: [String] = []
        /// Services of an earlier message that this one started again. They
        /// keep their data, so they are stopped and not removed.
        var started: [String] = []
        var network: String?
    }

    let specification: WorkspaceContainerSpecification
    let runner: any BinaryRunner
    let docker: DockerRuntimeResolution
    var healthWait = WorkspaceContainerService.HealthWait()
    /// For a check. It says something about the run's work only beside the
    /// services that run had, with their data: none is made, replaced,
    /// removed or downloaded, whatever the name of its image means by now.
    /// It also runs its command at once, where an agent takes minutes before
    /// its first one. So it gives every service time to become healthy.
    var usesOnlyExisting = false
    let report: @Sendable (WorkspaceContainerService.Step) async -> Void

    /// Puts a container that was there before on the network this
    /// preparation made. One Docker cannot connect will not start either,
    /// and is then made again.
    func connect(_ container: String, alias: String?, after made: Made) async throws {
        guard let network = made.network else { return }
        _ = try await run(["network", "connect"] + (alias.map { ["--alias", $0] } ?? []) + [network, container])
    }

    /// A service that cannot be made ready is reported and the work goes on
    /// without it, as with a start command that fails. Without the network
    /// the task's own container cannot be made, so that stops the launch.
    func prepare() async throws -> Made {
        guard let network = specification.networkName else {
            // A project whose file no longer names a service beside its own.
            if specification.environment.composeService != nil, !usesOnlyExisting {
                await Self.remove(of: specification.containerName, force: true) { [self] arguments, timeout in
                    await runner.run(path: docker.executablePath, args: arguments, timeout: timeout, environment: docker.environment)
                }
            }
            return Made()
        }
        var made = Made()
        do {
            let wanted = Set(specification.companions.map { specification.companionName($0.name) })
            // Services an earlier version of the project had.
            if !usesOnlyExisting {
                for name in try await Self.containers(of: specification.containerName, all: true, run: run) where !wanted.contains(name) {
                    try await remove(name)
                }
            }
            if try await !hasNetwork(network) {
                // Noted before Docker is asked, as for a container below.
                made.network = network
                try await createNetwork(network)
            }
            for service in specification.companions {
                let name = specification.companionName(service.name)
                var isNew = false
                do {
                    if let arguments = try await argumentsToCreate(service, name: name, made: &made) {
                        // Noted before Docker is asked: a launch cancelled in
                        // the middle may still have made it.
                        isNew = true
                        made.containers.append(name)
                        try await create(arguments, name: name, service: service)
                    }
                    let mustBeHealthy = service.waitsUntilHealthy == true
                    if usesOnlyExisting, !mustBeHealthy { _ = try await unhealthy(name, waits: true) }
                    if let detail = try await unhealthy(name, waits: mustBeHealthy) {
                        await report(.serviceFailed(service: service.name, detail: detail))
                    }
                } catch let problem as Problem where problem != .cancelled {
                    // One that was there before keeps its data: Docker may
                    // only have been slow to answer.
                    if isNew {
                        await discard(Made(containers: [name]))
                        made.containers.removeAll { $0 == name }
                    }
                    await report(.serviceFailed(service: service.name, detail: Self.detail(problem)))
                }
            }
        } catch {
            await discard(made)
            throw error
        }
        return made
    }

    /// Also after a cancellation, which would otherwise stop the removal too.
    func discard(_ made: Made) async {
        guard made != Made() else { return }
        await Task.detached {
            for name in made.containers.reversed() { _ = try? await run(["rm", "-f", "-v", name]) }
            if !made.started.isEmpty {
                let grace = DockerWorkspaceContainerStop.graceSeconds
                _ = try? await run(
                    ["stop", "--time", String(grace)] + made.started,
                    timeout: DockerWorkspaceContainerStop.timeout + Double(grace * made.started.count)
                )
            }
            if let network = made.network { _ = try? await run(["network", "rm", network]) }
        }.value
    }

    /// The services' containers of one task, read from Docker.
    static func containers(
        of owner: String, all: Bool, run: ([String]) async throws -> RunResult
    ) async throws -> [String] {
        let result = try await run(
            ["ps"] + (all ? ["-a"] : []) + ["--filter", "label=\(CompanionLabel.owner)=\(owner)", "--format", "{{.Names}}"]
        )
        guard result.isSuccess else { throw Problem.docker(Self.lastLine(result)) }
        return result.stdout.split(whereSeparator: \.isNewline).map(String.init).filter { $0.hasPrefix(owner + ".") }.sorted()
    }

    /// Gives the task's network back and stops the services beside its
    /// container. They hold no folder of this Mac, so nothing waits for
    /// Docker's answer about them.
    ///
    /// The network is tried first. A task without services has none, which
    /// ends this with one call; and one whose services could all not be made
    /// has only the network. Docker refuses while a service still runs on it.
    static func stop(of owner: String, run: ([String], TimeInterval) async -> RunResult) async {
        let timeout = WorkspaceContainerService.dockerTimeout
        let network = ["network", "rm", WorkspaceContainerSpecification.networkName(for: owner)]
        let removed = await run(network, timeout)
        let words = removed.stderr.lowercased()
        guard !removed.isSuccess, !words.contains("not found"), !words.contains("no such network") else { return }
        guard let names = try? await containers(of: owner, all: false, run: { await run($0, timeout) }), !names.isEmpty else { return }
        let grace = DockerWorkspaceContainerStop.graceSeconds
        _ = await run(["stop", "--time", String(grace)] + names, DockerWorkspaceContainerStop.timeout + Double(grace * names.count))
        _ = await run(network, timeout)
    }

    /// Removes them and the task's network, after the task's own container.
    static func remove(of owner: String, force: Bool, run: ([String], TimeInterval) async -> RunResult) async {
        let timeout = WorkspaceContainerService.dockerTimeout
        for name in (try? await containers(of: owner, all: true, run: { await run($0, timeout) })) ?? [] {
            _ = await run(["rm"] + (force ? ["-f"] : []) + ["-v", name], timeout)
        }
        // Docker refuses while a running container is still on it, which is right.
        _ = await run(["network", "rm", WorkspaceContainerSpecification.networkName(for: owner)], timeout)
    }

    // MARK: - One service

    /// Nil when the container that is there runs again. Otherwise what to
    /// make a new one with, after removing one that no longer fits.
    private func argumentsToCreate(
        _ service: ExecutionEnvironmentCompanionService, name: String, made: inout Made
    ) async throws -> [String]? {
        let imageID = if usesOnlyExisting { try await imageOfContainer(name) } else { try await image(service.image) }
        let labels = specification.companionLabels(service, imageID: imageID)
        if let existing = try await container(name) {
            // One that is still running kept its data and its warm caches.
            if existing.plan == labels[WorkspaceContainerSpecification.Label.plan] {
                if existing.isRunning { return nil }
                try await connect(name, alias: service.name, after: made)
                // Noted before Docker is asked, as a creation is.
                made.started.append(name)
                let started = try await run(["start", name])
                if started.isSuccess { return nil }
                made.started.removeAll { $0 == name }
                // It keeps its data unless it can never start again: Docker
                // lost the network it was made on and could not give it this one.
                let words = started.stderr.lowercased()
                guard !usesOnlyExisting, words.contains("network"), words.contains("not found") else {
                    throw Problem.docker(Self.lastLine(started))
                }
            }
            guard !usesOnlyExisting else { throw Problem.docker("Its container is not the one this run used.") }
            try await remove(name)
        }
        // Also one that went away since its image was read.
        guard !usesOnlyExisting else { throw Self.containerGone }
        return specification.companionCreateArguments(service, imageID: imageID, labels: labels)
    }

    private func create(_ arguments: [String], name: String, service: ExecutionEnvironmentCompanionService) async throws {
        var environment = docker.environment
        for key in WorkspaceContainerSpecification.removedVariables(of: service) { environment.removeValue(forKey: key) }
        let created = try await run(arguments, timeout: WorkspaceContainerService.dockerTimeout, environment: environment)
        guard created.isSuccess else { throw Problem.docker(Self.lastLine(created)) }
        let started = try await run(["start", name])
        guard started.isSuccess else { throw Problem.docker(Self.lastLine(started)) }
    }

    /// The image's ID, downloaded when it is not on this Mac. No shell is
    /// asked of it: the service runs its image's own program.
    private func image(_ name: String) async throws -> String {
        if let id = try await imageID(name) { return id }
        await report(.downloadingService(image: name))
        let outcome = await DockerImageBuildLock.shared.withLock(image: "container-image:\(name)") { () -> Result<String, Problem> in
            do {
                if let id = try await imageID(name) { return .success(id) }
                let pulled = try await run(["pull", name], timeout: 30 * 60)
                guard pulled.isSuccess else {
                    return .failure(.imageUnavailable("Docker could not download the image \(name). \(Self.lastLine(pulled))"))
                }
                guard let id = try await imageID(name) else {
                    return .failure(.imageUnavailable("Docker finished, but the image \(name) is not on this Mac."))
                }
                return .success(id)
            } catch let problem as Problem { return .failure(problem) } catch { return .failure(.docker(error.localizedDescription)) }
        }
        guard let outcome else { throw Problem.cancelled }
        return try outcome.get()
    }

    private func imageID(_ name: String) async throws -> String? {
        let result = try await run(["image", "inspect", "--format", "{{.Id}}", name], timeout: 10)
        guard result.isSuccess else {
            guard DockerImageInventoryService.reportsMissingImage(result.stderr) else { throw Problem.docker(Self.lastLine(result)) }
            return nil
        }
        let id = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        return id.isEmpty ? nil : id
    }

    /// Nil once Docker calls the container healthy, or when its image and its
    /// service declare no check. Otherwise what to tell the person. A service
    /// nobody waits for is only asked whether it is still there.
    private func unhealthy(_ name: String, waits: Bool) async throws -> String? {
        let start = ContinuousClock.now
        for check in 0..<(waits ? max(1, healthWait.checks) : 1) {
            if check > 0 {
                // Docker's own answers take time too, and the wait is one length however slow they are.
                guard start.duration(to: .now) < healthWait.limit else { break }
                try? await Task.sleep(for: healthWait.interval)
            }
            let result = try await run(
                ["container", "inspect", "--format", "{{.State.Running}}\t{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}", name],
                timeout: 10
            )
            guard result.isSuccess else { throw Problem.docker(Self.lastLine(result)) }
            let fields = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: "\t")
            guard fields.first == "true" else {
                let logs = try await run(["logs", "--tail", "5", name], timeout: 10)
                return "It stopped right after it started. \(WorkspaceContainerService.tail(logs.stdout + "\n" + logs.stderr, lines: 5, characters: 600))"
            }
            if !waits || fields.count < 2 || fields[1] == "healthy" || fields[1] == "none" { return nil }
        }
        return "It did not call itself healthy in time. Commands that need it may fail until it does."
    }

    // MARK: - Docker

    private func container(_ name: String) async throws -> (plan: String, isRunning: Bool)? {
        let label = WorkspaceContainerSpecification.Label.plan
        let result = try await run(
            ["container", "inspect", "--format", "{{.State.Running}}\t{{index .Config.Labels \"\(label)\"}}", name], timeout: 10
        )
        guard result.isSuccess else {
            let lower = result.stderr.lowercased()
            guard lower.contains("no such container") || lower.contains("no such object") else { throw Problem.docker(Self.lastLine(result)) }
            return nil
        }
        let fields = result.stdout.trimmingCharacters(in: .newlines).components(separatedBy: "\t")
        return (fields.count > 1 ? fields[1] : "", fields[0] == "true")
    }

    private static let containerGone = Problem.docker("The container this run used is gone.")

    /// The image a service's container was made from, as `docker create` was given it.
    private func imageOfContainer(_ name: String) async throws -> String {
        let result = try await run(["container", "inspect", "--format", "{{.Config.Image}}", name], timeout: 10)
        guard result.isSuccess else {
            let lower = result.stderr.lowercased()
            let isGone = lower.contains("no such container") || lower.contains("no such object")
            throw isGone ? Self.containerGone : Problem.docker(Self.lastLine(result))
        }
        return result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func remove(_ name: String) async throws {
        let result = try await run(["rm", "-f", "-v", name])
        guard result.isSuccess || result.stderr.lowercased().contains("no such container") else {
            throw Problem.docker(Self.lastLine(result))
        }
    }

    /// A network of that name which this copy of ASTRA did not make is never used.
    private func hasNetwork(_ name: String) async throws -> Bool {
        let label = WorkspaceContainerSpecification.Label.app
        let result = try await run(["network", "inspect", "--format", "{{index .Labels \"\(label)\"}}", name], timeout: 10)
        guard result.isSuccess else {
            let lower = result.stderr.lowercased()
            guard lower.contains("not found") || lower.contains("no such network") else { throw Problem.docker(Self.lastLine(result)) }
            return false
        }
        guard result.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == specification.app else {
            throw Problem.docker("A Docker network called \(name) is there already, and ASTRA did not make it.")
        }
        return true
    }

    private func createNetwork(_ name: String) async throws {
        var arguments = ["network", "create"]
        for (key, value) in specification.networkLabels.sorted(by: { $0.key < $1.key }) { arguments += ["--label", "\(key)=\(value)"] }
        let result = try await run(arguments + [name])
        guard result.isSuccess else { throw Problem.docker(Self.lastLine(result)) }
    }

    private func run(_ arguments: [String]) async throws -> RunResult {
        try await run(arguments, timeout: WorkspaceContainerService.dockerTimeout)
    }

    private func run(_ arguments: [String], timeout: TimeInterval, environment: [String: String]? = nil) async throws -> RunResult {
        let result = await runner.run(path: docker.executablePath, args: arguments, timeout: timeout, environment: environment ?? docker.environment)
        switch result.outcome {
        case .exited: return result
        case .cancelled: throw Problem.cancelled
        case .timedOut: throw Problem.docker("It did not answer in time.")
        case .launchFailed(let reason): throw Problem.docker(reason)
        }
    }

    /// Docker's own words, without the sentence about the task's container.
    private static func detail(_ problem: Problem) -> String {
        if case .docker(let detail) = problem { return detail.isEmpty ? "Docker gave no reason." : detail }
        return problem.errorDescription ?? ""
    }

    private static func lastLine(_ result: RunResult) -> String {
        DockerImagePreparationService.lastLine(result.stderr.isEmpty ? result.stdout : result.stderr)
    }
}
