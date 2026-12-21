import Foundation
import Testing
import ASTRACore
import ASTRAModels
import ASTRAPersistence
@testable import ASTRA
@testable import WorkspaceToolSupport

/// The container a task's commands run in is ready before the provider starts,
/// and what a project asks for is made once.
@Suite("Workspace container service")
@MainActor
struct WorkspaceContainerServiceTests {
    private final class Steps: @unchecked Sendable {
        private let lock = NSLock()
        private var _all: [WorkspaceContainerService.Step] = []
        var all: [WorkspaceContainerService.Step] { lock.withLock { _all } }
        func add(_ step: WorkspaceContainerService.Step) { lock.withLock { _all.append(step) } }
    }

    private func environment(
        _ folder: String, setup: [String] = [], start: [String] = [], volumes: [ExecutionEnvironmentNamedVolume]? = nil,
        image: String = "project:1", user: String? = nil
    ) -> WorkspaceExecutionEnvironment {
        var environment = WorkspaceExecutionEnvironment(id: "test", kind: .dockerImage, displayName: "Test", image: image)
        environment.mounts = [.init(hostPath: folder, containerPath: "/workspace", access: .readWrite, role: .workspace)]
        environment.setupCommands = setup.map { .init(phase: .create, group: "test", arguments: ["/bin/sh", "-c", $0]) }
            + start.map { .init(phase: .start, group: "test", arguments: ["/bin/sh", "-c", $0]) }
        environment.namedVolumes = volumes
        environment.user = user
        return environment
    }

    private func specification(
        _ environment: WorkspaceExecutionEnvironment, folder: String, task: UUID = UUID()
    ) throws -> WorkspaceContainerSpecification {
        try #require(WorkspaceContainerSpecification(environment: environment, currentDirectory: folder, taskID: task, app: "test"))
    }

    @discardableResult
    private func prepare(
        _ specification: WorkspaceContainerSpecification, on docker: StatefulFakeDocker, steps: Steps = Steps()
    ) async -> WorkspaceContainerProblem? {
        let result = await WorkspaceContainerService(runner: docker).prepare(specification, docker: docker.runtime) { steps.add($0) }
        guard case .failure(let problem) = result else { return nil }
        return problem
    }

    private func folder() throws -> String {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("astra-container-\(UUID())")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url.path
    }

    // MARK: - One container per task

    @Test("The first run creates the task's container and the next one only starts it again")
    func secondRunStartsTheSameContainer() async throws {
        let docker = StatefulFakeDocker()
        docker.images["project:1"] = .init(id: "sha256:one")
        let folder = try folder()
        let task = UUID()
        let spec = try specification(environment(folder), folder: folder, task: task)

        #expect(await prepare(spec, on: docker) == nil)
        #expect(docker.containers[spec.containerName]?.isRunning == true)
        #expect(docker.count("create") == 1)

        docker.containers[spec.containerName]?.isRunning = false
        docker.forgetCalls()
        let steps = Steps()
        #expect(await prepare(spec, on: docker, steps: steps) == nil)
        #expect(docker.calls.map(\.first) == ["image", "container", "start"])
        // Nothing to tell the person about.
        #expect(steps.all.isEmpty)
        #expect(spec.containerName == "astra-test-\(task.uuidString.lowercased())")
    }

    @Test("A container left running starts afresh; one Docker cannot start is made again")
    func containerInAnotherState() async throws {
        let docker = StatefulFakeDocker()
        docker.images["project:1"] = .init(id: "sha256:one")
        let folder = try folder()
        let spec = try specification(environment(folder), folder: folder)
        await prepare(spec, on: docker)
        docker.forgetCalls()
        #expect(await prepare(spec, on: docker) == nil)
        #expect(docker.count("restart") == 1 && docker.count("create") == 0)

        let once = Steps()
        docker.onStart = { _ in
            defer { once.add(.building) }
            return once.all.isEmpty ? StatefulFakeDocker.failed("error mounting: no such file or directory") : StatefulFakeDocker.ok()
        }
        #expect(await prepare(spec, on: docker) == nil)
        #expect(docker.count("rm") == 1 && docker.count("create") == 1)
    }

    @Test("Another image, mount or variable means another container, never a stale one")
    func changedPlanReplacesTheContainer() async throws {
        let docker = StatefulFakeDocker()
        docker.images["project:1"] = .init(id: "sha256:one")
        let folder = try folder()
        let task = UUID()
        await prepare(try specification(environment(folder), folder: folder, task: task), on: docker)

        docker.images["project:1"]?.id = "sha256:two"
        await prepare(try specification(environment(folder), folder: folder, task: task), on: docker)
        #expect(docker.count("create") == 2)

        var readOnly = environment(folder)
        readOnly.mounts[0].access = .readOnly
        await prepare(try specification(readOnly, folder: folder, task: task), on: docker)
        #expect(docker.count("create") == 3)

        var variable = environment(folder)
        variable.containerVariables = ["MODE": "test"]
        await prepare(try specification(variable, folder: folder, task: task), on: docker)
        #expect(docker.count("create") == 4)
        #expect(docker.containers.count == 1)
    }

    // MARK: - Image

    @Test("A missing image is downloaded once for two tasks at the same time; one that is here is not touched")
    func imageIsObtainedOnce() async throws {
        let docker = StatefulFakeDocker()
        docker.workTime = .milliseconds(100)
        let folder = try folder()
        let image = "registry.test/\(UUID().uuidString.lowercased()):1"
        let steps = Steps()
        let (first, second) = (
            try specification(environment(folder, image: image), folder: folder),
            try specification(environment(folder, image: image), folder: folder)
        )
        async let one = prepare(first, on: docker, steps: steps)
        async let two = prepare(second, on: docker, steps: steps)
        #expect(await one == nil)
        #expect(await two == nil)
        #expect(docker.count("pull") == 1)
        // The one that waits says so too.
        #expect(steps.all == [.downloading, .downloading])
        #expect(docker.containers.count == 2)
    }

    @Test("A project's own image is built from its definition, and not from one that changed since")
    func projectImageIsBuilt() async throws {
        let project = try ContainerProjectFixture("F2-one-stage")
        defer { project.remove() }
        let found = try #require(ContainerDefinitionResolver.definitions(folder: project.path, title: "App").first)
        var environment = found.environment
        environment.mounts = [.init(hostPath: project.path, containerPath: "/workspace", access: .readWrite, role: .workspace)]
        let spec = try specification(environment, folder: project.path)
        let docker = StatefulFakeDocker()
        let steps = Steps()
        #expect(await prepare(spec, on: docker, steps: steps) == nil)
        #expect(steps.all == [.building])
        #expect(docker.count("build") == 1 && docker.count("pull") == 0)

        docker.images = [:]
        try project.write("FROM alpine:3.20\nRUN echo changed\n", to: "Dockerfile")
        let problem = await prepare(spec, on: docker)
        #expect(problem?.stopReason == "docker_image_unavailable")
        #expect(problem?.localizedDescription.contains("have changed") == true)
        #expect(docker.count("build") == 1)
    }

    @Test("When Docker does not answer nothing is built, downloaded or removed")
    func dockerDown() async throws {
        let docker = StatefulFakeDocker()
        docker.isDown = true
        let folder = try folder()
        let problem = await prepare(try specification(environment(folder), folder: folder), on: docker)
        #expect(problem?.stopReason == "docker_container_start_failed")
        #expect(docker.calls.count == 1)
    }

    // MARK: - Setup

    @Test("Setup runs once for a checkout: not again for a second run, another task or another attachment")
    func setupRunsOnce() async throws {
        let docker = StatefulFakeDocker()
        docker.images["project:1"] = .init(id: "sha256:one")
        let folder = try folder()
        let base = environment(folder, setup: ["install one", "install two"], start: ["start me"])
        let steps = Steps()
        let first = try specification(base, folder: folder)
        #expect(await prepare(first, on: docker, steps: steps) == nil)
        #expect(docker.commands() == ["install one", "install two", "start me"])
        #expect(steps.all == [.settingUp])
        // The task's container holds what setup did, and setup's own is gone.
        let result = try #require(docker.images.first { $0.key.hasPrefix("astra-setup:") })
        #expect(docker.containers[first.containerName]?.image == result.value.id)
        #expect(Array(docker.containers.keys) == [first.containerName])

        docker.forgetCalls()
        await prepare(first, on: docker)
        await prepare(try specification(base, folder: folder), on: docker)
        var attached = base
        attached.mounts.append(.init(hostPath: "/etc/hosts", containerPath: "/mnt/astra/a", access: .readOnly, role: .additionalPath))
        attached.mounts[0].access = .readOnly
        await prepare(try specification(attached, folder: folder), on: docker)
        // What the definition runs at each start does run each time.
        #expect(docker.commands().filter { $0 != "start me" } == [])
        #expect(docker.commands().count == 3)
    }

    @Test("Setup runs again when it changes, for another checkout, and when a volume is gone")
    func setupRunsAgain() async throws {
        let docker = StatefulFakeDocker()
        docker.images["project:1"] = .init(id: "sha256:one")
        let (folder, other) = (try folder(), try folder())
        let volumes = [ExecutionEnvironmentNamedVolume(name: "packages", containerPath: "/workspace/.venv")]
        let first = try specification(environment(folder, setup: ["install"], volumes: volumes), folder: folder)
        await prepare(first, on: docker)
        #expect(docker.commands() == ["install"])

        await prepare(try specification(environment(other, setup: ["install"], volumes: volumes), folder: other), on: docker)
        #expect(docker.commands() == ["install", "install"])
        // Each checkout has its own packages.
        #expect(docker.volumes.count == 2)

        await prepare(try specification(environment(folder, setup: ["install more"], volumes: volumes), folder: folder), on: docker)
        #expect(docker.commands().last == "install more")

        docker.containers = [:]
        docker.volumes = [:]
        docker.forgetCalls()
        await prepare(try specification(environment(folder, setup: ["install more"], volumes: volumes), folder: folder), on: docker)
        #expect(docker.commands() == ["install more"])
    }

    @Test("A failed setup stops the launch with its output, leaves nothing that looks finished, and runs again")
    func failedSetup() async throws {
        let docker = StatefulFakeDocker()
        docker.images["project:1"] = .init(id: "sha256:one")
        docker.onExec = { $0.last == "install" ? StatefulFakeDocker.failed("no matching version for thing") : StatefulFakeDocker.ok() }
        let folder = try folder()
        let volumes = [ExecutionEnvironmentNamedVolume(name: "packages", containerPath: "/workspace/.venv")]
        let spec = try specification(environment(folder, setup: ["install"], volumes: volumes), folder: folder)

        let problem = await prepare(spec, on: docker)
        #expect(problem == .setupFailed(command: "install", output: "no matching version for thing"))
        #expect(docker.containers.isEmpty)
        #expect(!docker.images.keys.contains { $0.hasPrefix("astra-setup:") })

        docker.onExec = { _ in StatefulFakeDocker.ok() }
        #expect(await prepare(spec, on: docker) == nil)
        #expect(docker.commands() == ["install", "install"])
    }

    @Test("A setup that fails after a volume was lost does not hide behind the earlier result")
    func failedRepeatOfSetup() async throws {
        let docker = StatefulFakeDocker()
        docker.images["project:1"] = .init(id: "sha256:one")
        let folder = try folder()
        let volumes = [ExecutionEnvironmentNamedVolume(name: "packages", containerPath: "/workspace/.venv")]
        let spec = try specification(environment(folder, setup: ["install"], volumes: volumes), folder: folder)
        await prepare(spec, on: docker)
        docker.containers = [:]
        docker.volumes = [:]
        docker.onExec = { $0.last == "install" ? StatefulFakeDocker.failed("offline") : StatefulFakeDocker.ok() }
        #expect(await prepare(spec, on: docker) != nil)
        // The volume exists now, and is empty.
        #expect(await prepare(spec, on: docker) != nil)
    }

    @Test("A run cut short between losing a volume and setting up again leaves no finished setup behind")
    func volumeLostThenCutShort() async throws {
        let docker = StatefulFakeDocker()
        docker.images["project:1"] = .init(id: "sha256:one")
        let folder = try folder()
        let volumes = [ExecutionEnvironmentNamedVolume(name: "packages", containerPath: "/workspace/.venv")]
        let spec = try specification(environment(folder, setup: ["install"], volumes: volumes), folder: folder)
        await prepare(spec, on: docker)
        docker.containers = [:]
        docker.volumes = [:]
        docker.forgetCalls()
        await prepare(spec, on: docker)
        let removal = try #require(docker.calls.firstIndex { $0.starts(with: ["image", "rm"]) })
        let creation = try #require(docker.calls.firstIndex { $0.starts(with: ["volume", "create"]) })
        #expect(removal < creation)
        #expect(docker.commands() == ["install"])
    }

    @Test("A run that may only read the project starts without a setup that could not run, and says so")
    func failedSetupOfAReadOnlyRun() async throws {
        let docker = StatefulFakeDocker()
        docker.images["project:1"] = .init(id: "sha256:one")
        docker.onExec = { $0.last == "install" ? StatefulFakeDocker.failed("read-only file system") : StatefulFakeDocker.ok() }
        let folder = try folder()
        var environment = environment(folder, setup: ["install"])
        environment.mounts[0].access = .readOnly
        let spec = try specification(environment, folder: folder)
        let steps = Steps()
        #expect(await prepare(spec, on: docker, steps: steps) == nil)
        #expect(steps.all == [.settingUp, .setupSkipped])
        #expect(docker.containers[spec.containerName]?.image == "sha256:one")
    }

    @Test("A start command that fails is said once and does not stop the work")
    func failedStartCommand() async throws {
        let docker = StatefulFakeDocker()
        docker.images["project:1"] = .init(id: "sha256:one")
        let folder = try folder()
        let spec = try specification(environment(folder, start: ["start me"]), folder: folder)
        docker.onExec = { _ in StatefulFakeDocker.failed("sudo: command not found") }
        let steps = Steps()
        #expect(await prepare(spec, on: docker, steps: steps) == nil)
        #expect(steps.all == [.startFailed(command: "start me", output: "sudo: command not found", isNew: true)])
        #expect(docker.containers.count == 1)

        #expect(await prepare(spec, on: docker, steps: steps) == nil)
        #expect(steps.all.last == .startFailed(command: "start me", output: "sudo: command not found", isNew: false))
        #expect(docker.commands().filter { $0 == "start me" }.count == 2)
    }

    @Test("A start command that fails does not keep the next one from starting")
    func independentStartCommands() async throws {
        let docker = StatefulFakeDocker()
        docker.images["project:1"] = .init(id: "sha256:one")
        let folder = try folder()
        docker.onExec = { $0.last == "optional" ? StatefulFakeDocker.failed("not here") : StatefulFakeDocker.ok() }
        let steps = Steps()
        #expect(await prepare(try specification(environment(folder, start: ["optional", "serve"]), folder: folder), on: docker, steps: steps) == nil)
        #expect(docker.commands() == ["optional", "serve"])
        #expect(steps.all == [.startFailed(command: "optional", output: "not here", isNew: true)])
    }

    @Test("The project's start commands do not run beside a credential; its setup, which has none, does")
    func startCommandsAndCredentials() async throws {
        let docker = StatefulFakeDocker()
        docker.images["project:1"] = .init(id: "sha256:one")
        let folder = try folder()
        var environment = environment(folder, setup: ["install"], start: ["serve", "other"])
        environment.setCredentialProjections([.gcpADC()])
        let steps = Steps()
        let spec = try specification(environment, folder: folder)
        #expect(await prepare(spec, on: docker, steps: steps) == nil)
        #expect(await prepare(spec, on: docker, steps: steps) == nil)
        #expect(docker.commands() == ["install"])
        #expect(steps.all == [.settingUp, .startSkipped(commands: ["serve", "other"]), .startSkipped(commands: ["serve", "other"])])
        #expect(!WorkspaceContainerSpecification.leavesOutStartCommands(self.environment(folder, start: ["serve"])))
    }

    @Test("A setup whose container Docker does not confirm gone stops the launch", arguments: [true, false])
    func setupContainerStays(isReadOnly: Bool) async throws {
        let docker = StatefulFakeDocker()
        docker.images["project:1"] = .init(id: "sha256:one")
        docker.refusesRemoval = true
        let folder = try folder()
        var environment = environment(folder, setup: ["install"])
        if isReadOnly {
            environment.mounts[0].access = .readOnly
            docker.onExec = { _ in StatefulFakeDocker.failed("read-only file system") }
        }
        let spec = try specification(environment, folder: folder)
        #expect(await prepare(spec, on: docker) != nil)
        #expect(docker.containers[spec.containerName] == nil)
    }

    @Test("What a read-only run could set up never passes for the project's whole setup")
    func readOnlySetupIsKeptApart() async throws {
        let docker = StatefulFakeDocker()
        docker.images["project:1"] = .init(id: "sha256:one")
        let folder = try folder()
        // Ends well whether or not it could write.
        let writable = environment(folder, setup: ["install || true"], start: ["touch started"])
        var readOnly = writable
        readOnly.mounts[0].access = .readOnly
        docker.onExec = { $0.last == "touch started" ? StatefulFakeDocker.failed("read-only file system") : StatefulFakeDocker.ok() }
        let steps = Steps()
        #expect(await prepare(try specification(readOnly, folder: folder), on: docker, steps: steps) == nil)
        #expect(steps.all == [.settingUp, .startFailed(command: "touch started", output: "read-only file system", isNew: true)])
        docker.onExec = { _ in StatefulFakeDocker.ok() }
        await prepare(try specification(readOnly, folder: folder), on: docker)
        #expect(docker.commands().filter { $0.hasPrefix("install") }.count == 1)

        await prepare(try specification(writable, folder: folder), on: docker)
        #expect(docker.commands().filter { $0.hasPrefix("install") }.count == 2)
        // The whole setup serves read-only runs as well.
        await prepare(try specification(readOnly, folder: folder), on: docker)
        #expect(docker.commands().filter { $0.hasPrefix("install") }.count == 2)
    }

    @Test("A container that was made but not finished is not used again")
    func halfMadeContainer() async throws {
        let docker = StatefulFakeDocker()
        docker.images["project:1"] = .init(id: "sha256:one")
        let folder = try folder()
        let volumes = [ExecutionEnvironmentNamedVolume(name: "packages", containerPath: "/workspace/.venv")]
        let spec = try specification(environment(folder, volumes: volumes, user: "dev"), folder: folder)
        docker.onExec = { _ in StatefulFakeDocker.failed("chown: not permitted") }
        #expect(await prepare(spec, on: docker) != nil)
        #expect(docker.containers.isEmpty)

        // The volume is there by now, and still has to be handed over.
        docker.onExec = { _ in StatefulFakeDocker.ok() }
        docker.forgetCalls()
        #expect(await prepare(spec, on: docker) == nil)
        #expect(docker.calls.contains { $0.contains("chown") })
    }

    @Test("A problem with the container fails the task; there is nothing to approve")
    func problemsAreFinal() {
        let problems: [WorkspaceContainerProblem] = [.imageUnavailable(""), .noShell(""), .setupFailed(command: "", output: ""), .docker("")]
        #expect(problems.allSatisfy { AgentRuntimeWorker.isTerminalRuntimeStop($0.stopReason) })
    }

    @Test("Two tasks of one checkout set it up once, at the same time")
    func simultaneousSetup() async throws {
        let docker = StatefulFakeDocker()
        docker.images["project:1"] = .init(id: "sha256:one")
        docker.workTime = .milliseconds(100)
        let folder = try folder()
        let environment = environment(folder, setup: ["install"])
        let (first, second) = (try specification(environment, folder: folder), try specification(environment, folder: folder))
        async let one = prepare(first, on: docker)
        async let two = prepare(second, on: docker)
        #expect(await one == nil)
        #expect(await two == nil)
        #expect(docker.commands() == ["install"])
        #expect(docker.containers.count == 2)
    }

    @Test("Two tasks of one checkout with different setups do not install at the same time")
    func differentSetupsOfOneCheckout() async throws {
        let docker = StatefulFakeDocker()
        docker.images["project:1"] = .init(id: "sha256:one")
        docker.workTime = .milliseconds(100)
        let folder = try folder()
        let volumes = [ExecutionEnvironmentNamedVolume(name: "packages", containerPath: "/workspace/.venv")]
        let first = try specification(environment(folder, setup: ["install one"], volumes: volumes), folder: folder)
        let second = try specification(environment(folder, setup: ["install two"], volumes: volumes), folder: folder)
        async let one = prepare(first, on: docker)
        async let two = prepare(second, on: docker)
        #expect(await one == nil)
        #expect(await two == nil)
        let setups = docker.calls.indices.filter { docker.calls[$0].first == "create" && docker.calls[$0].contains { $0.hasPrefix("astra-setup-") } }
        let commits = docker.calls.indices.filter { docker.calls[$0].first == "commit" }
        #expect(setups.count == 2 && commits.count == 2)
        // Named only once its container is gone.
        for commit in commits {
            let name = docker.calls[commit][1]
            let removal = try #require(docker.calls.indices.first { $0 > commit && docker.calls[$0] == ["rm", "-f", "-v", name] })
            #expect(removal < (try #require(docker.calls.indices.first { $0 > commit && docker.calls[$0].first == "tag" })))
        }
        #expect(try #require(commits.first) < (try #require(setups.last)))
    }

    @Test("Setup gets the checkout and its volumes, and none of the task's credentials or output")
    func setupBoundary() async throws {
        let docker = StatefulFakeDocker()
        docker.images["project:1"] = .init(id: "sha256:one")
        let folder = try folder()
        var environment = environment(folder, setup: ["install"])
        environment.mounts += [
            .init(hostPath: "/tmp/task", containerPath: "/mnt/astra/task", access: .readWrite, role: .taskFolder),
            .init(hostPath: "/tmp/gcloud", containerPath: "/root/.config/gcloud", access: .readOnly, role: .credential),
            .init(hostPath: "/tmp/private", containerPath: "/mnt/astra/input-1", access: .readOnly, role: .additionalPath),
            .init(hostPath: folder + "/kept", containerPath: "/workspace/kept", access: .readOnly, role: .additionalPath),
            .init(hostPath: "/tmp/repo/.git", containerPath: "/tmp/repo/.git", access: .readOnly, role: .additionalPath),
            // From an imported workspace's own settings.
            .init(hostPath: "/tmp/keys", containerPath: "/secrets", access: .readWrite, role: .workspace),
            .init(hostPath: folder + "/.config/gcloud", containerPath: "/root/.config/gcloud", access: .readOnly, role: .credential)
        ]
        try FileManager.default.createDirectory(atPath: folder + "/.config/gcloud", withIntermediateDirectories: true)
        // Other tasks of a workspace whose folder is the checkout.
        try FileManager.default.createDirectory(atPath: folder + "/.astra/tasks/other", withIntermediateDirectories: true)
        // An older version's task folder, beside the project's own `tasks` code.
        for name in ["99EA3A92", "code"] { try FileManager.default.createDirectory(atPath: folder + "/tasks/" + name, withIntermediateDirectories: true) }
        await prepare(try #require(WorkspaceContainerSpecification(
            environment: environment, currentDirectory: folder, taskID: UUID(), app: "test", projectFolders: ["/tmp/repo/.git"]
        )), on: docker)
        let creations = docker.calls.filter { $0.first == "create" }.map { $0.joined(separator: " ") }
        #expect(creations.count == 2)
        #expect(creations[0].contains("astra-setup-") && creations[0].contains(":/workspace:rw"))
        // The credential's folder is covered, never mounted.
        #expect(!creations[0].contains("/mnt/astra/task") && !creations[0].contains("gcloud:"))
        // Another task starts from the result, so what this one attached stays out.
        #expect(!creations[0].contains("/mnt/astra/input-1") && !creations[0].contains("/secrets"))
        #expect(creations[0].contains("--tmpfs /workspace/.astra/tasks") && !creations[1].contains("--tmpfs"))
        #expect(creations[0].contains("--tmpfs /workspace/.config/gcloud"))
        #expect(creations[0].contains("--tmpfs /workspace/tasks/99EA3A92") && !creations[0].contains("--tmpfs /workspace/tasks "))
        #expect(creations[0].contains("/workspace/kept:ro") && creations[0].contains("/tmp/repo/.git:ro"))
        #expect(creations[1].contains("/mnt/astra/task") && creations[1].contains("gcloud") && creations[1].contains("/mnt/astra/input-1"))
    }

    @Test("Cancelling during setup stops it and removes its container")
    func cancelledSetup() async throws {
        let docker = StatefulFakeDocker()
        docker.images["project:1"] = .init(id: "sha256:one")
        docker.workTime = .seconds(30)
        let folder = try folder()
        let spec = try specification(environment(folder, setup: ["install"]), folder: folder)
        let work = Task { await prepare(spec, on: docker) }
        for _ in 0..<500 where docker.commands().isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        work.cancel()
        #expect(await work.value == .cancelled)
        #expect(docker.containers.isEmpty)
    }

    // MARK: - User, shell and variables

    @Test("Commands run as the project's user, who owns the new volumes; a user the image lacks is not fatal")
    func projectUser() async throws {
        let docker = StatefulFakeDocker()
        docker.images["project:1"] = .init(id: "sha256:one")
        let folder = try folder()
        let volumes = [ExecutionEnvironmentNamedVolume(name: "packages", containerPath: "/workspace/.venv")]
        let spec = try specification(environment(folder, volumes: volumes, user: "dev"), folder: folder)
        #expect(await prepare(spec, on: docker) == nil)
        let creation = try #require(docker.calls.first { $0.first == "create" })
        #expect(creation.firstIndex(of: "--user").map { creation[$0 + 1] } == "dev")
        #expect(docker.calls.contains(["exec", "--user", "0", spec.containerName, "chown", "dev", "/workspace/.venv"]))

        docker.onProbe = {
            $0.contains("--user") ? StatefulFakeDocker.failed("unable to find user dev: no matching entries in passwd file", code: 125)
                : StatefulFakeDocker.ok()
        }
        let steps = Steps()
        docker.containers = [:]
        #expect(await prepare(spec, on: docker, steps: steps) == nil)
        #expect(steps.all == [.userMissing("dev")])
        #expect(docker.calls.last { $0.first == "create" }?.contains("--user") == false)
    }

    @Test("An image with no shell is named before anything is made from it")
    func imageWithoutShell() async throws {
        let docker = StatefulFakeDocker()
        docker.images["project:1"] = .init(id: "sha256:one")
        docker.onProbe = { _ in StatefulFakeDocker.failed(#"exec: "sh": executable file not found in $PATH: unknown."#, code: 127) }
        let folder = try folder()
        let problem = await prepare(try specification(environment(folder), folder: folder), on: docker)
        #expect(problem?.stopReason == "docker_image_without_shell")
        #expect(problem?.localizedDescription.contains("project:1 has no shell") == true)
        #expect(docker.count("create") == 0)
    }

    @Test("A variable that refers to the image gets the image's value")
    func imageVariables() async throws {
        let docker = StatefulFakeDocker()
        docker.images["project:1"] = .init(id: "sha256:one", environment: ["PATH=/opt/go/bin:/usr/bin", "ROOT=/srv"])
        let folder = try folder()
        var environment = environment(folder, setup: ["ls ${containerEnv:ROOT} ${HOME}"])
        environment.containerVariables = ["PATH": "${containerEnv:PATH}:/x", "LIB": "${containerEnv:ROOT}/lib${containerEnv:NOPE}"]
        await prepare(try specification(environment, folder: folder), on: docker)
        let creation = try #require(docker.calls.last { $0.first == "create" })
        #expect(creation.contains("LIB=/srv/lib"))
        #expect(creation.contains { $0.hasPrefix("PATH=") && $0.contains(":/opt/go/bin:") && $0.contains(":/x") })
        #expect(docker.commands() == ["ls /srv ${HOME}"])
        #expect(DevContainerVariables.expandingContainerValues(in: "${containerEnv:A:b}/${containerEnv:", image: [:]) == "b/${containerEnv:")
    }

    @Test("Credential values travel in Docker's environment and never in its arguments")
    func credentialValues() async throws {
        let docker = StatefulFakeDocker()
        docker.images["project:1"] = .init(id: "sha256:one", user: "app")
        let folder = try folder()
        var environment = environment(folder)
        environment.setCredentialProjections([.gcpADC()])
        let spec = try specification(environment, folder: folder)
        #expect(!spec.configuration.containerEnvironment.isEmpty)
        #expect(await prepare(spec, on: docker) == nil)
        let index = try #require(docker.calls.firstIndex { $0.first == "create" })
        #expect(docker.calls[index].contains("GOOGLE_APPLICATION_CREDENTIALS"))
        #expect(!docker.calls[index].contains { $0.hasPrefix("GOOGLE_APPLICATION_CREDENTIALS=") })
        #expect(docker.environments[index]["GOOGLE_APPLICATION_CREDENTIALS"]?.isEmpty == false)
        // The image's user can reach what is mounted in root's home.
        #expect(docker.calls.contains { $0.contains("chmod") })
    }

    // MARK: - Where things go

    @Test("A checkout moved from the definition's path takes its volumes and setup with it")
    func movedCheckout() throws {
        let folder = try folder()
        var environment = environment(folder, setup: ["install"], volumes: [
            .init(name: "inside", containerPath: "/srv/app/.venv"), .init(name: "cache", containerPath: "/var/cache/x")
        ])
        environment.containerWorkingDirectory = "/srv/app"
        let spec = try specification(environment, folder: folder)
        #expect(spec.setupDirectory == "/workspace")
        #expect(spec.volumes.map(\.containerPath) == ["/workspace/.venv", "/var/cache/x"])
        #expect(spec.volumes.allSatisfy { $0.name.hasPrefix("astra-") })
    }

    @Test("What a definition wrote about its folder follows the checkout, and other paths stay")
    func movedCheckoutCommands() throws {
        let folder = try folder()
        var environment = environment(folder, setup: ["python -m venv /srv/app/.venv && ls /srv/app2 /x/srv/app"], start: ["cd /srv/app; ls"])
        environment.containerWorkingDirectory = "/srv/app"
        environment.containerVariables = ["PYTHONPATH": "/srv/app/src:/srv/app:/lib", "URL": "https://example.org/srv/app"]
        let spec = try specification(environment, folder: folder)
        #expect(spec.createCommands.map(\.arguments.last) == ["python -m venv /workspace/.venv && ls /srv/app2 /x/srv/app"])
        #expect(spec.startCommands.map(\.arguments.last) == ["cd /workspace; ls"])
        #expect(spec.configuration.projectEnvironment == [
            "PYTHONPATH": "/workspace/src:/workspace:/lib", "URL": "https://example.org/srv/app"
        ])
    }

    @Test("Two copies of ASTRA with the same imported task use two containers")
    func nameCarriesTheApp() throws {
        let folder = try folder()
        let task = UUID()
        let names = try ["dev-1", "prod-2"].map {
            try #require(WorkspaceContainerSpecification(
                environment: environment(folder), currentDirectory: folder, taskID: task, app: $0
            )).containerName
        }
        #expect(Set(names).count == 2)
        #expect(names.allSatisfy { $0.hasPrefix("astra-") && $0.hasSuffix(task.uuidString.lowercased()) })
    }

    @Test("A volume inside a read-only checkout is left out unless its folder exists")
    func volumeInAReadOnlyCheckout() throws {
        let folder = try folder()
        var environment = environment(folder, volumes: [.init(name: "packages", containerPath: "/workspace/.venv")])
        environment.mounts[0].access = .readOnly
        #expect(try specification(environment, folder: folder).volumes.isEmpty)
        try FileManager.default.createDirectory(atPath: folder + "/.venv", withIntermediateDirectories: true)
        #expect(try specification(environment, folder: folder).volumes.count == 1)
    }

    @Test("A run whose commands are on the Mac, or whose provider is in the container, needs none")
    func noContainer() throws {
        let folder = try folder()
        #expect(WorkspaceContainerSpecification(environment: .host, currentDirectory: folder, taskID: UUID()) == nil)
        var inside = environment(folder)
        inside.providerPlacement = .container
        #expect(WorkspaceContainerSpecification(environment: inside, currentDirectory: folder, taskID: UUID()) == nil)
    }

    // MARK: - What the person reads

    @Test("What a launch says while it prepares stays with the task, not with the copy the launch works on")
    func preparationEventsStayWithTheTask() async throws {
        let h = try HeadlessChatHarness(persistentStore: true); defer { h.cleanup() }
        let task = h.makeTask(runtime: .claudeCode, goal: "Run dbt", model: "test")
        let owner = try #require(RuntimeExecutionOwner.acquire(task: task, context: h.context, maxRunSeconds: 60))
        defer { owner.finish() }
        let launch = DetachedLaunchProjection(AgentTaskLaunchSnapshot(task: task), from: task)
        defer { withExtendedLifetime(launch) {} }
        let docker = StatefulFakeDocker()
        docker.images["project:1"] = .init(id: "sha256:one")
        let runtime = docker.runtime
        let runner = AgentRuntimeProcessRunner(dockerRuntimeProvider: { runtime })
        runner.workspaceContainerService = WorkspaceContainerService(runner: docker)
        runner.configureExecutionOwner(owner)
        let folder = h.workspaceURL.path
        let plan = AgentRuntimeProcessLaunchPlan(
            runtime: .claudeCode, executablePath: "/usr/bin/false", arguments: [], currentDirectory: folder, environment: [:],
            browserShimDirectory: nil, providerVersion: nil, parsesJSONLines: false,
            executionEnvironment: environment(folder, setup: ["install"])
        )
        let context = AgentRuntimeProcessLaunchContext(
            prompt: "Run dbt", task: launch.task, workspacePath: folder, executablePath: "/usr/bin/false",
            providerHomeDirectory: "", permissionPolicy: .restricted, executionPolicy: .default, permissionManifest: nil, timeoutSeconds: 5
        )
        #expect(await runner.prepareWorkspaceContainer(for: plan, context: context) == nil)
        let texts = task.events.filter { $0.type == WorkspaceContainerPreparationEvent.eventType.rawValue }
            .sorted { $0.timestamp < $1.timestamp }
            .compactMap { WorkspaceContainerPreparationEvent.visibleText(payload: $0.payload) }
        #expect(texts.count == 2)
        #expect(texts.first?.contains("setup") == true)
        #expect(texts.last?.hasPrefix("Container ready") == true)
    }

    @Test("Each step has its words; a failure is told by the run's own error")
    func eventText() throws {
        func text(_ event: WorkspaceContainerPreparationEvent) throws -> String? {
            WorkspaceContainerPreparationEvent.visibleText(payload: String(decoding: try JSONEncoder().encode(event), as: UTF8.self))
        }
        #expect(try text(.init(.building, image: "x"))?.contains("Building") == true)
        #expect(try text(.init(.downloading, image: "x:1"))?.contains("x:1") == true)
        #expect(try text(.init(.userMissing("dev"), image: "x"))?.contains("dev") == true)
        #expect(try text(.init(stage: .ready, image: "x", seconds: 75)) == "Container ready after 1 min 15 s.")
        #expect(try text(.init(stage: .failed, image: "x", detail: "why")) == nil)
        #expect(WorkspaceContainerPreparationEvent.visibleText(payload: "not json") == nil)
    }
}
