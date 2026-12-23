import CryptoKit
import Foundation
import Testing
@testable import ASTRACore
import ASTRAModels
import ASTRAPersistence
@testable import ASTRA
@testable import WorkspaceToolSupport

/// The services a Compose project runs beside the workspace's own container:
/// ASTRA's own containers on a network of the task's, made with the task's
/// container and gone with it. GitHub's runners have no Docker, so these
/// assert the exact commands Docker is given.
@Suite("Workspace container companions")
struct WorkspaceContainerCompanionsTests {
    private typealias Label = WorkspaceContainerSpecification.Label
    private typealias CompanionLabel = WorkspaceContainerSpecification.CompanionLabel
    private typealias Service = ExecutionEnvironmentCompanionService
    private typealias Step = WorkspaceContainerService.Step

    private final class Steps: @unchecked Sendable {
        private let lock = NSLock()
        private var _all: [Step] = []
        var all: [Step] { lock.withLock { _all } }
        func add(_ step: Step) { lock.withLock { _all.append(step) } }
    }

    private let database = Service(
        name: "db", image: "postgres:16", command: ["postgres", "-c", "fsync=off"], variables: ["POSTGRES_DB": "app"],
        volumePaths: ["/var/lib/postgresql/data"],
        healthCheck: .init(command: "pg_isready", interval: 2, timeout: 3, retries: 5, startPeriod: 10), waitsUntilHealthy: true
    )
    private let cache = Service(name: "cache", image: "redis:7-alpine")

    private func docker() -> StatefulFakeDocker {
        let docker = StatefulFakeDocker()
        docker.images = [
            "project:1": .init(id: "sha256:one"), "postgres:16": .init(id: "sha256:pg"), "redis:7-alpine": .init(id: "sha256:redis")
        ]
        return docker
    }

    private func folder() throws -> String {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("astra-companions-\(UUID())")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url.path
    }

    private func environment(_ folder: String, services: [Service]) -> WorkspaceExecutionEnvironment {
        WorkspaceExecutionEnvironment(
            id: "compose:test", kind: .dockerCompose, displayName: "Test Compose", sourcePath: folder, image: "project:1",
            composeService: "app",
            mounts: [.init(hostPath: folder, containerPath: "/workspace", access: .readWrite, role: .workspace)],
            companionServices: services
        )
    }

    private func specification(
        _ environment: WorkspaceExecutionEnvironment, folder: String, task: UUID = UUID()
    ) throws -> WorkspaceContainerSpecification {
        try #require(WorkspaceContainerSpecification(environment: environment, currentDirectory: folder, taskID: task, app: "test"))
    }

    @discardableResult
    private func prepare(
        _ specification: WorkspaceContainerSpecification, on docker: StatefulFakeDocker, steps: Steps = Steps(),
        waitLimit: Duration = .seconds(90)
    ) async -> WorkspaceContainerProblem? {
        var service = WorkspaceContainerService(runner: docker)
        service.healthWait = .init(checks: 3, interval: .zero, limit: waitLimit)
        let result = await service.prepare(specification, docker: docker.runtime) { steps.add($0) }
        guard case .failure(let problem) = result else { return nil }
        return problem
    }

    private func creates(_ docker: StatefulFakeDocker) -> [String] {
        docker.calls.filter { $0.first == "create" }.map { $0[($0.firstIndex(of: "--name") ?? 0) + 1] }
    }

    @Test("Unset variables remove image values without copying the Docker client's environment")
    func unsetVariables() async throws {
        let docker = docker()
        let folder = try folder()
        var db = database
        db.unsetVariables = ["DB_MODE", "POSTGRES_DB", "--invalid"]
        var environment = environment(folder, services: [db])
        environment.unsetContainerVariables = ["MODE", "EXPLICIT"]
        environment.containerVariables = ["EXPLICIT": "project"]
        let task = UUID()
        let spec = try specification(environment, folder: folder, task: task)
        let runtime = DockerRuntimeResolver.resolution(
            executablePath: "/fake/docker", environment: ["PATH": "/usr/bin:/bin", "MODE": "host", "DB_MODE": "host"]
        )
        let result = await WorkspaceContainerService(runner: docker).prepare(spec, docker: runtime) { _ in }
        guard case .success = result else { Issue.record("Container preparation failed"); return }

        let calls = docker.calls
        let companion = try #require(calls.firstIndex { $0.first == "create" && !$0.contains("-i") })
        let workspace = try #require(calls.firstIndex { $0.first == "create" && $0.contains("-i") })
        #expect(calls[companion].contains(["--env", "DB_MODE"]))
        #expect(!calls[companion].contains("--invalid"))
        #expect(calls[companion].contains(["--env", "POSTGRES_DB=app"]))
        #expect(docker.environments[companion]["DB_MODE"] == nil)
        #expect(calls[workspace].contains(["--env", "MODE"]))
        #expect(calls[workspace].contains(["--env", "EXPLICIT=project"]))
        #expect(docker.environments[workspace]["MODE"] == nil)
        #expect(docker.environments[workspace]["DB_MODE"] == "host")

        var changed = environment
        changed.unsetContainerVariables = nil
        changed.companionServices?[0].unsetVariables = nil
        let previous = try specification(changed, folder: folder, task: task)
        #expect(spec.planDigest(imageID: "sha256:one") != previous.planDigest(imageID: "sha256:one"))
        #expect(spec.companionPlanDigest(db, imageID: "sha256:pg") != previous.companionPlanDigest(database, imageID: "sha256:pg"))
        #expect(try JSONDecoder().decode(WorkspaceExecutionEnvironment.self, from: JSONEncoder().encode(environment)) == environment)
    }

    @Test("A project that passes DOCKER_HOST through still gets its containers in the Docker the launch checked")
    func dockerClientSettingsStay() async throws {
        let docker = docker()
        let folder = try folder()
        let steering = [
            "DOCKER_CONFIG": "/Users/me/.docker", "DOCKER_CERT_PATH": "/Users/me/certs", "DOCKER_TLS_VERIFY": "1",
            "DOCKER_API_VERSION": "1.47", "PATH": "/usr/bin:/bin", "HOME": "/Users/me", "TMPDIR": "/tmp/me",
            "SSH_AUTH_SOCK": "/tmp/agent"
        ]
        let names = steering.keys + ["DOCKER_HOST", "DOCKER_CONTEXT", "HTTPS_PROXY", "TOKEN", "home"]
        var db = database
        db.unsetVariables = names
        var environment = environment(folder, services: [db])
        environment.unsetContainerVariables = names
        let spec = try specification(environment, folder: folder)
        let runtime = DockerContextSnapshot(name: "", endpoint: "unix:///checked.sock").pinning(
            DockerRuntimeResolver.resolution(executablePath: "/fake/docker", environment: steering.merging(["TOKEN": "of-this-mac", "HTTPS_PROXY": "http://proxy"]) { $1 })
        )
        let result = await WorkspaceContainerService(runner: docker).prepare(spec, docker: runtime) { _ in }
        guard case .success = result else { Issue.record("Container preparation failed"); return }
        let creates = docker.calls.indices.filter { docker.calls[$0].first == "create" }
        #expect(creates.count == 2)
        for index in creates {
            #expect(docker.environments[index]["DOCKER_HOST"] == "unix:///checked.sock")
            for (key, value) in steering where key != "PATH" { #expect(docker.environments[index][key] == value, "\(key)") }
            #expect(docker.environments[index]["PATH"] != nil && docker.environments[index]["TOKEN"] == nil)
            // Docker is told of the names it can do without, and of no other.
            // A proxy is one: unnamed, the container gets the one in Docker's settings.
            #expect(docker.environments[index]["HTTPS_PROXY"] == nil)
            let call = docker.calls[index]
            let bare = call.indices.filter { call[$0] == "--env" }.map { call[$0 + 1] }.filter { !$0.contains("=") }
            #expect(bare == ["HTTPS_PROXY", "TOKEN", "home"])
        }
    }

    @Test("A provider inside the container gets no value of this Mac for a variable the project passes through")
    @MainActor
    func providerInsideTheContainer() throws {
        let folder = try folder()
        var environment = environment(folder, services: [])
        environment.providerPlacement = .container
        environment.runtimeExecutablePath = "/usr/local/bin/claude"
        environment.environmentKeyAllowlist = ["FOO"]
        environment.unsetContainerVariables = ["MODE", "FOO", "DOCKER_CONFIG"]
        let task = AgentTask(title: "T", goal: "G", workspace: Workspace(name: "W", primaryPath: folder))
        let plan = try DockerExecutionPlanner.plan(
            base: AgentRuntimeProcessLaunchPlan(
                runtime: .claudeCode, executablePath: "/host/claude", arguments: [], currentDirectory: folder,
                environment: ["FOO": "allowed", "MODE": "of-this-mac"], browserShimDirectory: nil, providerVersion: nil,
                parsesJSONLines: false, commandPlannedFields: [:]
            ),
            environment: environment, task: task, runID: UUID(),
            dockerRuntime: DockerRuntimeResolver.resolution(
                executablePath: "/fake/docker", environment: ["PATH": "/bin", "MODE": "of-this-mac", "DOCKER_CONFIG": "/config"]
            )
        ).get()
        #expect(plan.environment["MODE"] == nil && plan.arguments.contains(["--env", "MODE"]))
        #expect(plan.environment["FOO"] == "allowed" && plan.arguments.filter { $0 == "FOO" }.count == 1)
        #expect(plan.environment["DOCKER_CONFIG"] == "/config" && !plan.arguments.contains("DOCKER_CONFIG"))
    }

    @Test("An environment saved before unset variables were kept reads the same, so its containers are not made again")
    func savedBeforeUnsetVariables() throws {
        let folder = try folder()
        var environment = environment(folder, services: [cache])
        environment.companionServices = nil
        environment.composeService = nil
        environment.containerVariables = ["A": "1"]
        // What the digest was made of before: no word about the new field.
        #expect(environment.definitionFieldsDigest == SHA256.hash(data: Data(#"{"variables":{"A":"1"}}"#.utf8))
            .map { String(format: "%02x", $0) }.joined())

        environment.companionServices = [cache]
        environment.composeService = "app"
        let text = String(decoding: try JSONEncoder().encode(environment), as: UTF8.self)
        #expect(!text.lowercased().contains("unset"))
        let saved = try JSONDecoder().decode(WorkspaceExecutionEnvironment.self, from: Data(text.utf8))
        #expect(saved == environment)
        let spec = try specification(saved, folder: folder)
        // Every variable is given with its value, as before.
        let service = spec.companionCreateArguments(cache, imageID: "sha256:redis")
        let own = DockerWorkspaceContainerStart.createArguments(configuration: spec.configuration, imagePATH: nil)
        #expect(!service.contains("--env"))
        #expect(own.indices.filter { own[$0] == "--env" }.map { own[$0 + 1] }.allSatisfy { $0.contains("=") })
    }

    // MARK: - Made with the task's container

    @Test("The services start in order on a network of the task's own, before the task's container")
    func networkAndStartOrder() async throws {
        let docker = docker()
        let folder = try folder()
        let task = UUID()
        let spec = try specification(environment(folder, services: [database, cache]), folder: folder, task: task)
        let name = spec.containerName
        let network = "\(name)-net"

        #expect(await prepare(spec, on: docker) == nil)

        #expect(spec.networkName == network)
        #expect(docker.networks == [network: [Label.app: "test", Label.task: task.uuidString]])
        #expect(docker.calls.first { $0.starts(with: ["network", "create"]) } == [
            "network", "create", "--label", "\(Label.app)=test", "--label", "\(Label.task)=\(task.uuidString)", network
        ])
        #expect(creates(docker) == ["\(name).db", "\(name).cache", name])
        #expect(docker.calls.filter { $0.first == "start" }.map(\.last) == ["\(name).db", "\(name).cache", name])
        for container in [name, "\(name).db", "\(name).cache"] {
            #expect(docker.containers[container]?.isRunning == true)
            #expect(docker.containers[container]?.network == network)
        }
        // Each is reached by the name the project gave it.
        #expect(docker.containers[name]?.aliases == ["app"])
        #expect(docker.containers["\(name).db"]?.aliases == ["db"])

        // Exactly what the project asked for and ASTRA allows: no folder of
        // this Mac, no port, nothing privileged.
        let digest = spec.companionPlanDigest(database, imageID: "sha256:pg")
        #expect(docker.calls.first { $0.first == "create" } == [
            "create", "--name", "\(name).db",
            "--label", "\(Label.app)=test",
            "--label", "\(Label.checkout)=\(spec.checkoutPath)",
            "--label", "\(CompanionLabel.owner)=\(name)",
            "--label", "\(Label.plan)=\(digest)",
            "--label", "\(CompanionLabel.service)=db",
            "--label", "\(Label.task)=\(task.uuidString)",
            "--network", network, "--network-alias", "db",
            "--volume", "/var/lib/postgresql/data",
            "--env", "POSTGRES_DB=app",
            "--health-cmd", "pg_isready", "--health-interval", "2s", "--health-timeout", "3s", "--health-retries", "5",
            "--health-start-period", "10s",
            "sha256:pg", "postgres", "-c", "fsync=off"
        ])
        let own = try #require(docker.calls.last { $0.first == "create" })
        #expect(own.contains(["--network", network, "--network-alias", "app"]))
    }

    @Test("An image that is not on this Mac is downloaded, and the person is told which")
    func downloadsAServiceImage() async throws {
        let docker = docker()
        docker.images["redis:7-alpine"] = nil
        let folder = try folder()
        let steps = Steps()
        let spec = try specification(environment(folder, services: [cache]), folder: folder)

        #expect(await prepare(spec, on: docker, steps: steps) == nil)
        #expect(docker.calls.contains(["pull", "redis:7-alpine"]))
        #expect(steps.all == [.downloadingService(image: "redis:7-alpine")])
        #expect(docker.containers["\(spec.containerName).cache"]?.isRunning == true)
    }

    @Test("The next message starts the same containers again on a network made for it, and no container is made twice")
    func nextMessageReusesEverything() async throws {
        let docker = docker()
        let folder = try folder()
        let spec = try specification(environment(folder, services: [database, cache]), folder: folder)
        let name = spec.containerName
        await prepare(spec, on: docker)
        _ = await DockerWorkspaceContainerStop(runner: docker).stop(containerName: name, dockerRuntime: docker.runtime, localEndpoint: nil)
        // A task that waits for its next message holds no network.
        #expect(docker.networks.isEmpty && docker.containers.count == 3)

        docker.forgetCalls()
        let steps = Steps()
        #expect(await prepare(spec, on: docker, steps: steps) == nil)

        #expect(creates(docker).isEmpty && docker.count("rm") == 0)
        // Docker knows a network by its ID, so each container is put on the new one.
        let network = "\(name)-net"
        #expect(docker.calls.filter { ["network", "start"].contains($0[0]) && $0[1] != "inspect" }.map { Array($0.dropFirst()) } == [
            ["create", "--label", "com.coral.astra.app=test", "--label", "com.coral.astra.task=\(spec.configuration.taskID)", network],
            ["connect", "--alias", "db", network, "\(name).db"], ["\(name).db"],
            ["connect", "--alias", "cache", network, "\(name).cache"], ["\(name).cache"],
            ["connect", "--alias", "app", network, name], [name]
        ])
        #expect(steps.all.isEmpty)
        #expect(docker.containers.values.allSatisfy { $0.isRunning })

        // Cut short, as by a quit: everything is still up. Nothing is made or connected again.
        docker.forgetCalls()
        #expect(await prepare(spec, on: docker) == nil)
        #expect(creates(docker).isEmpty && docker.count("network", "create") == 0 && docker.count("network", "connect") == 0)
        #expect(docker.count("restart") == 1 && docker.count("start") == 0)
    }

    @Test("A stopped container Docker cannot put on the new network is made again")
    func containerThatCannotRejoin() async throws {
        let docker = docker()
        let folder = try folder()
        let spec = try specification(environment(folder, services: [cache]), folder: folder)
        let name = spec.containerName
        await prepare(spec, on: docker)
        _ = await DockerWorkspaceContainerStop(runner: docker).stop(containerName: name, dockerRuntime: docker.runtime, localEndpoint: nil)
        // As when Docker lost track of them: the connect is refused, so the start is too.
        docker.containers = docker.containers.mapValues { var gone = $0; gone.networkID = -1; return gone }
        docker.refusesConnect = true
        docker.forgetCalls()

        #expect(await prepare(spec, on: docker) == nil)
        #expect(creates(docker) == ["\(name).cache", name])
        #expect(docker.containers.values.allSatisfy { $0.isRunning })
        #expect(docker.networks.count == 1)
    }

    @Test("A service that changed is made again, one the project dropped is removed, and the others stay")
    func changedAndDroppedServices() async throws {
        let docker = docker()
        let folder = try folder()
        let task = UUID()
        let first = try specification(environment(folder, services: [database, cache]), folder: folder, task: task)
        let name = first.containerName
        await prepare(first, on: docker)
        docker.forgetCalls()

        var changed = database
        changed.variables = ["POSTGRES_DB": "other"]
        await prepare(try specification(environment(folder, services: [changed, cache]), folder: folder, task: task), on: docker)
        // Its own container does not depend on what a service is made from.
        #expect(creates(docker) == ["\(name).db"])
        #expect(docker.calls.contains(["rm", "-f", "-v", "\(name).db"]))

        // Built again under the same name is another image, so another container.
        docker.images["redis:7-alpine"]?.id = "sha256:redis2"
        docker.forgetCalls()
        await prepare(try specification(environment(folder, services: [changed, cache]), folder: folder, task: task), on: docker)
        #expect(creates(docker) == ["\(name).cache"])

        docker.forgetCalls()
        await prepare(try specification(environment(folder, services: [changed]), folder: folder, task: task), on: docker)
        #expect(creates(docker).isEmpty)
        #expect(Set(docker.containers.keys) == [name, "\(name).db"])
        #expect(docker.networks.count == 1)
    }

    // MARK: - A service that does not come up

    @Test("A service others wait for is given time to call itself healthy")
    func waitsUntilHealthy() async throws {
        let docker = docker()
        let asked = Steps()
        docker.health = { name in
            // The cache has a check too, and nobody waits for it.
            guard name.hasSuffix(".db") else { return "starting" }
            defer { asked.add(.building) }
            return asked.all.count < 2 ? "starting" : "healthy"
        }
        let folder = try folder()
        let steps = Steps()
        let spec = try specification(environment(folder, services: [database, cache]), folder: folder)

        #expect(await prepare(spec, on: docker, steps: steps) == nil)
        #expect(asked.all.count == 3)
        #expect(steps.all.isEmpty)

        // The wait is one length however slow Docker's answers are: once it
        // is over, no further check begins.
        let slow = try specification(environment(folder, services: [database]), folder: folder)
        let before = asked.all.count
        docker.health = { _ in asked.add(.building); return "starting" }
        let late = Steps()
        #expect(await prepare(slow, on: docker, steps: late, waitLimit: .zero) == nil)
        #expect(asked.all.count == before + 1)
        #expect(late.all.count == 1)
    }

    @Test("One that never is, or stops at once, is reported and the work goes on without it")
    func unhealthyServiceIsReported() async throws {
        let docker = docker()
        docker.health = { _ in "unhealthy" }
        let folder = try folder()
        let steps = Steps()
        let spec = try specification(environment(folder, services: [database]), folder: folder)

        #expect(await prepare(spec, on: docker, steps: steps) == nil)
        #expect(steps.all == [.serviceFailed(
            service: "db", detail: "It did not call itself healthy in time. Commands that need it may fail until it does."
        )])
        #expect(docker.containers[spec.containerName]?.isRunning == true)

        let other = try specification(environment(folder, services: [database]), folder: folder)
        docker.exitsAtOnce = ["\(other.containerName).db"]
        let stopped = Steps()
        #expect(await prepare(other, on: docker, steps: stopped) == nil)
        #expect(stopped.all == [.serviceFailed(service: "db", detail: "It stopped right after it started. the service's last words")])
        #expect(docker.containers[other.containerName]?.isRunning == true)

        // Also one that nobody waits for.
        let third = try specification(environment(folder, services: [cache]), folder: folder)
        docker.exitsAtOnce = ["\(third.containerName).cache"]
        let unawaited = Steps()
        #expect(await prepare(third, on: docker, steps: unawaited) == nil)
        #expect(unawaited.all == [.serviceFailed(service: "cache", detail: "It stopped right after it started. the service's last words")])
    }

    @Test("A service Docker cannot make is reported, leaves nothing, and the task's container still starts")
    func serviceThatCannotBeMade() async throws {
        let docker = docker()
        docker.onCreate = { $0.contains("sha256:pg") ? StatefulFakeDocker.failed("Error: invalid health check") : StatefulFakeDocker.ok() }
        let folder = try folder()
        let steps = Steps()
        let spec = try specification(environment(folder, services: [database, cache]), folder: folder)

        #expect(await prepare(spec, on: docker, steps: steps) == nil)
        #expect(steps.all == [.serviceFailed(service: "db", detail: "Error: invalid health check")])
        #expect(Set(docker.containers.keys) == [spec.containerName, "\(spec.containerName).cache"])
    }

    @Test("When no service could be made, the network made for them still goes when the run ends")
    func networkWithoutServices() async throws {
        let docker = docker()
        docker.onCreate = { $0.contains("-i") ? StatefulFakeDocker.ok() : StatefulFakeDocker.failed("Error: no such image") }
        let folder = try folder()
        let steps = Steps()
        let spec = try specification(environment(folder, services: [database, cache]), folder: folder)

        #expect(await prepare(spec, on: docker, steps: steps) == nil)
        #expect(steps.all.count == 2)
        #expect(Array(docker.containers.keys) == [spec.containerName] && docker.networks.count == 1)

        docker.forgetCalls()
        _ = await DockerWorkspaceContainerStop(runner: docker)
            .stop(containerName: spec.containerName, dockerRuntime: docker.runtime, localEndpoint: nil)
        #expect(docker.calls.map { $0.prefix(2).joined(separator: " ") } == ["stop --time", "network rm"])
        #expect(docker.networks.isEmpty)
    }

    @Test("A service of an earlier message that Docker cannot start keeps its data, and is reported")
    func serviceThatCannotStartAgain() async throws {
        let docker = docker()
        let folder = try folder()
        let spec = try specification(environment(folder, services: [database]), folder: folder)
        let name = spec.containerName
        await prepare(spec, on: docker)
        _ = await DockerWorkspaceContainerStop(runner: docker).stop(containerName: name, dockerRuntime: docker.runtime, localEndpoint: nil)
        docker.onStart = { $0.hasSuffix(".db") ? StatefulFakeDocker.failed("Error: OCI runtime create failed") : StatefulFakeDocker.ok() }
        docker.forgetCalls()
        let steps = Steps()

        #expect(await prepare(spec, on: docker, steps: steps) == nil)
        #expect(steps.all == [.serviceFailed(service: "db", detail: "Error: OCI runtime create failed")])
        #expect(docker.count("rm") == 0 && creates(docker).isEmpty)
        #expect(docker.containers["\(name).db"] != nil)
    }

    @Test("A service that was there before keeps its data when Docker is slow to answer about it")
    func slowAnswerKeepsAnExistingService() async throws {
        let docker = docker()
        let folder = try folder()
        let spec = try specification(environment(folder, services: [database]), folder: folder)
        let name = spec.containerName
        await prepare(spec, on: docker)
        docker.health = { _ in "no answer" }
        docker.forgetCalls()
        let steps = Steps()

        #expect(await prepare(spec, on: docker, steps: steps) == nil)
        #expect(steps.all == [.serviceFailed(service: "db", detail: "Error: daemon is busy")])
        #expect(docker.count("rm") == 0 && creates(docker).isEmpty)
        #expect(docker.containers["\(name).db"]?.isRunning == true)
    }

    // MARK: - A creation that fails leaves nothing

    @Test("When the task's container cannot be made, the services and network made for it go too")
    func failedCreationLeavesNothing() async throws {
        let docker = docker()
        let folder = try folder()
        let task = UUID()
        let spec = try specification(environment(folder, services: [database, cache]), folder: folder, task: task)
        docker.onCreate = { $0.contains("-i") ? StatefulFakeDocker.failed("Error: no space left on device") : StatefulFakeDocker.ok() }

        #expect(await prepare(spec, on: docker) != nil)
        #expect(docker.containers.isEmpty)
        #expect(docker.networks.isEmpty)

        // What an earlier message made is the task's, and stays.
        docker.onCreate = { _ in StatefulFakeDocker.ok() }
        await prepare(spec, on: docker)
        var other = environment(folder, services: [database, cache])
        other.containerVariables = ["MODE": "test"]
        docker.onCreate = { $0.contains("-i") ? StatefulFakeDocker.failed("Error: no space left on device") : StatefulFakeDocker.ok() }
        #expect(await prepare(try specification(other, folder: folder, task: task), on: docker) != nil)
        #expect(Set(docker.containers.keys) == ["\(spec.containerName).db", "\(spec.containerName).cache"])
        #expect(docker.networks.count == 1)

        // Started again for a message whose container cannot be made: stopped
        // again with their data, and the network made for it is given back.
        _ = await DockerWorkspaceContainerStop(runner: docker)
            .stop(containerName: spec.containerName, dockerRuntime: docker.runtime, localEndpoint: nil)
        #expect(await prepare(try specification(other, folder: folder, task: task), on: docker) != nil)
        #expect(Set(docker.containers.keys) == ["\(spec.containerName).db", "\(spec.containerName).cache"])
        #expect(docker.containers.values.allSatisfy { !$0.isRunning })
        #expect(docker.networks.isEmpty)
    }

    @Test("A project that no longer names a service beside its own leaves none behind")
    func projectWithoutServicesNow() async throws {
        let docker = docker()
        let folder = try folder()
        let task = UUID()
        await prepare(try specification(environment(folder, services: [database]), folder: folder, task: task), on: docker)
        // Also for a dev container that works in a Compose service.
        var withoutServices = environment(folder, services: [])
        withoutServices.kind = .devcontainer
        let alone = try specification(withoutServices, folder: folder, task: task)
        _ = await DockerWorkspaceContainerStop(runner: docker)
            .stop(containerName: alone.containerName, dockerRuntime: docker.runtime, localEndpoint: nil)
        #expect(docker.containers.count == 2)

        #expect(await prepare(alone, on: docker) == nil)
        #expect(Array(docker.containers.keys) == [alone.containerName])
        #expect(docker.networks.isEmpty)
        #expect(docker.containers[alone.containerName]?.network == "bridge")
    }

    @Test("A launch that is cancelled while a service's image downloads leaves no container and no network")
    func cancelledCreationLeavesNothing() async throws {
        let docker = docker()
        docker.images["redis:7-alpine"] = nil
        docker.workTime = .seconds(5)
        let folder = try folder()
        let spec = try specification(environment(folder, services: [database, cache]), folder: folder)

        let launch = Task { await prepare(spec, on: docker) }
        // The database is up and the download has begun.
        for _ in 0..<500 where !docker.calls.contains(["pull", "redis:7-alpine"]) { try await Task.sleep(for: .milliseconds(10)) }
        launch.cancel()

        #expect(await launch.value == .cancelled)
        #expect(docker.containers.isEmpty)
        #expect(docker.networks.isEmpty)
    }

    @Test("A network of the task's name that ASTRA did not make is not used")
    func foreignNetwork() async throws {
        let docker = docker()
        let folder = try folder()
        let spec = try specification(environment(folder, services: [cache]), folder: folder)
        docker.networks["\(spec.containerName)-net"] = ["com.docker.compose.project": "someone-elses"]

        let problem = await prepare(spec, on: docker)
        #expect(problem == .docker("A Docker network called \(spec.containerName)-net is there already, and ASTRA did not make it."))
        #expect(docker.containers.isEmpty)
        #expect(docker.networks.count == 1)
    }

    // MARK: - Boundary

    @Test("A service gets no folder of this Mac, no credential and none of the task's variables")
    func servicesGetNothingOfTheTasks() async throws {
        let docker = docker()
        let folder = try folder()
        var environment = environment(folder, services: [database, cache])
        let credential = ExecutionEnvironmentCredentialProjection.gcpADC(hostPath: (folder as NSString).appendingPathComponent(".config/gcloud"))
        environment.credentialProjections = [credential]
        environment.mounts.append(.init(
            hostPath: credential.hostPath, containerPath: credential.containerPath, access: .readOnly, role: .credential
        ))
        environment.containerVariables = ["TASK_ONLY": "1"]
        environment.unsetContainerVariables = ["GOOGLE_APPLICATION_CREDENTIALS"]
        environment.namedVolumes = [.init(name: "packages", containerPath: "/workspace/node_modules")]
        let spec = try specification(environment, folder: folder)
        await prepare(spec, on: docker)

        let services = docker.calls.filter { $0.first == "create" && !$0.contains("-i") }
        #expect(services.count == 2)
        for arguments in services {
            let values = arguments.indices.filter { arguments[$0] == "--volume" }.map { arguments[$0 + 1] }
            // A volume of the container's own: a path, never `source:target`.
            #expect(values.allSatisfy { $0.hasPrefix("/") && !$0.contains(":") })
            #expect(!arguments.contains { $0.contains("gcloud") || $0.contains("TASK_ONLY") || $0.contains("packages") })
            for name in credential.environment.keys { #expect(!arguments.contains { $0.hasPrefix(name) }) }
            let variables = arguments.indices.filter { arguments[$0] == "--env" }.map { arguments[$0 + 1] }
            #expect(variables == [] || variables == ["POSTGRES_DB=app"])
            for option in ["--mount", "--privileged", "--cap-add", "--security-opt", "--publish", "-p", "--pid", "--device"] {
                #expect(!arguments.contains(option))
            }
            #expect(arguments.contains(["--network", "\(spec.containerName)-net"]))
        }
        // The credential still reaches the workspace's own container.
        let own = try #require(docker.calls.last { $0.first == "create" })
        #expect(own.contains { $0.contains("gcloud") } && own.contains("TASK_ONLY=1"))
        let ownIndex = try #require(docker.calls.lastIndex { $0.first == "create" })
        #expect(environment.effectiveCredentialProjections == [credential])
        #expect(docker.environments[ownIndex]["GOOGLE_APPLICATION_CREDENTIALS"] == credential.environment["GOOGLE_APPLICATION_CREDENTIALS"])
    }

    @Test("A saved service whose words could change what Docker is asked is never started")
    func unsafeSavedServices() throws {
        let folder = try folder()
        let saved = [
            Service(name: "--privileged", image: "redis:7-alpine"),
            Service(name: "db", image: "--volume=/:/host"),
            Service(name: "files", image: "alpine:3.20", volumePaths: ["/:/host"]),
            Service(name: "relative", image: "alpine:3.20", volumePaths: ["data"]),
            Service(name: "ok", image: "alpine:3.20", volumePaths: ["/data"])
        ]
        let spec = try specification(environment(folder, services: saved), folder: folder)
        #expect(spec.companions.map(\.name) == ["ok"])

        // With none left there is no network either, and nothing to name.
        let none = try specification(environment(folder, services: Array(saved.dropLast())), folder: folder)
        #expect(none.networkName == nil && none.networkAliases.isEmpty)
        #expect(none.configuration.network == "bridge")
    }

    @Test("Another set of services is another plan for the task's own container only through its network")
    func planDigest() throws {
        let folder = try folder()
        let task = UUID()
        let plain = try specification(environment(folder, services: []), folder: folder, task: task)
        let one = try specification(environment(folder, services: [cache]), folder: folder, task: task)
        let two = try specification(environment(folder, services: [cache, database]), folder: folder, task: task)

        // Joining the task's network is a different container.
        #expect(plain.planDigest(imageID: "sha256:one") != one.planDigest(imageID: "sha256:one"))
        // A service more or less changes only that service's container.
        #expect(one.planDigest(imageID: "sha256:one") == two.planDigest(imageID: "sha256:one"))
        #expect(one.companionPlanDigest(cache, imageID: "sha256:redis") == two.companionPlanDigest(cache, imageID: "sha256:redis"))
        #expect(one.companionPlanDigest(cache, imageID: "sha256:redis") != one.companionPlanDigest(cache, imageID: "sha256:other"))
        // And the definition is another one, which is what a pinned task compares.
        #expect(ContainerDefinitionResolver.resolvedFingerprint(plain.environment)
            != ContainerDefinitionResolver.resolvedFingerprint(one.environment))
        #expect(ContainerDefinitionResolver.resolvedFingerprint(one.environment)
            != ContainerDefinitionResolver.resolvedFingerprint(two.environment))
    }

    @Test("The agent is told which services run beside its container and how to reach them")
    @MainActor
    func promptNamesTheServices() throws {
        let folder = try folder()
        let task = AgentTask(title: "Run", goal: "Run", workspace: Workspace(name: "App", primaryPath: folder))
        task.executionEnvironmentSnapshotJSON = ExecutionEnvironmentStore.encode(environment(folder, services: [database, cache]))
        let section = try #require(AgentPromptExecutionEnvironmentSection.section(for: task, codeDir: folder))
        #expect(section.text.contains("db (postgres:16), cache (redis:7-alpine)"))
        #expect(section.text.contains("Reach each by its name as the host name, not as localhost."))

        task.executionEnvironmentSnapshotJSON = ExecutionEnvironmentStore.encode(environment(folder, services: []))
        let plain = try #require(AgentPromptExecutionEnvironmentSection.section(for: task, codeDir: folder))
        #expect(!plain.text.contains("beside this container"))
    }

    // MARK: - Gone with the task's container

    @Test("When a run ends its services stop after its container, and Docker's answer about the container is the outcome")
    func servicesStopWithTheRun() async throws {
        let docker = docker()
        let folder = try folder()
        let spec = try specification(environment(folder, services: [database, cache]), folder: folder)
        let name = spec.containerName
        await prepare(spec, on: docker)
        docker.forgetCalls()

        let outcome = await DockerWorkspaceContainerStop(runner: docker)
            .stop(containerName: name, dockerRuntime: docker.runtime, localEndpoint: nil)

        #expect(outcome == .stopped)
        // Docker refuses to remove the network while a service runs on it,
        // which is how a task with services is told from one without.
        #expect(docker.calls == [
            ["stop", "--time", "5", name],
            ["network", "rm", "\(name)-net"],
            ["ps", "--filter", "label=\(CompanionLabel.owner)=\(name)", "--format", "{{.Names}}"],
            ["stop", "--time", "5", "\(name).cache", "\(name).db"],
            ["network", "rm", "\(name)-net"]
        ])
        #expect(docker.containers.values.allSatisfy { !$0.isRunning })
        // Stopped, not removed: the next message finds its data again. The
        // network is given back, because Docker has room for few.
        #expect(docker.containers.count == 3 && docker.networks.isEmpty)
    }

    @Test("Deleting the task removes its services and its network with its container")
    func servicesGoWithTheTask() async throws {
        let docker = docker()
        let folder = try folder()
        let (mine, other) = (
            try specification(environment(folder, services: [database, cache]), folder: folder),
            try specification(environment(folder, services: [cache]), folder: folder)
        )
        await prepare(mine, on: docker)
        await prepare(other, on: docker)
        var cleanup = WorkspaceContainerCleanup(runner: docker, app: "test")
        let runtime = docker.runtime
        cleanup.localDocker = { runtime }

        // A container that is still running is left alone, with all it has.
        await cleanup.removing([mine.containerName], force: false)
        #expect(docker.containers.count == 5 && docker.networks.count == 2)

        await cleanup.removing([mine.containerName], force: true)
        #expect(Set(docker.containers.keys) == [other.containerName, "\(other.containerName).cache"])
        #expect(Set(docker.networks.keys) == ["\(other.containerName)-net"])
    }

    @Test("At launch what a missing or finished task left goes, a service left running is stopped, and nothing else is touched")
    func sweep() async throws {
        let docker = docker()
        let folder = try folder()
        let (gone, done, idle, busy) = (UUID(), UUID(), UUID(), UUID())
        var names: [UUID: String] = [:]
        for task in [gone, done, idle, busy] {
            let spec = try specification(environment(folder, services: [cache]), folder: folder, task: task)
            await prepare(spec, on: docker)
            names[task] = spec.containerName
        }
        // The idle task's own container stopped; its service was left running.
        docker.containers[try #require(names[idle])]?.isRunning = false
        // Not ASTRA's, or another copy's, whatever they are called.
        docker.networks["compose_default"] = [:]
        docker.networks["astra-other-net"] = [Label.app: "prod", Label.task: gone.uuidString]
        docker.networks["mine"] = [Label.app: "test", Label.task: gone.uuidString]
        var cleanup = WorkspaceContainerCleanup(runner: docker, app: "test")
        let runtime = docker.runtime
        cleanup.localDocker = { runtime }

        await cleanup.sweep { id in [gone: .missing, done: .finished, idle: .idle, busy: .running][id] ?? .unknown }

        let (idleName, busyName) = (try #require(names[idle]), try #require(names[busy]))
        #expect(Set(docker.containers.keys) == [idleName, "\(idleName).cache", busyName, "\(busyName).cache"])
        #expect(docker.containers["\(idleName).cache"]?.isRunning == false)
        #expect(docker.containers["\(busyName).cache"]?.isRunning == true && docker.containers[busyName]?.isRunning == true)
        // A task that waits holds no network.
        #expect(Set(docker.networks.keys) == ["\(busyName)-net", "compose_default", "astra-other-net", "mine"])
    }
}
