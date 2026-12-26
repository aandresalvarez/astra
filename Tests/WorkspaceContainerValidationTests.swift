import Foundation
import SwiftData
import Testing
import ASTRACore
import ASTRAModels
import ASTRAPersistence
@testable import ASTRA

/// A check of a container task runs in that task's container or not at all.
@Suite("Workspace container validation", .serialized)
@MainActor
struct WorkspaceContainerValidationTests {
    /// Stands for this Mac. A container task must never reach it.
    private actor HostRunner: ValidationCommandRunning {
        private(set) var commands: [String] = []
        func run(
            command: String, workingDirectory: String, environment: [String: String], additionalWritablePaths: [String]
        ) async -> ValidationCommandResult {
            commands.append(command)
            return ValidationCommandResult(exitCode: 0, stdout: "ran on the Mac", stderr: "")
        }
    }

    /// A task whose run is over: its container was made, used and stopped.
    @MainActor
    private final class Fixture {
        nonisolated static let command = "swift test --filter Focused"
        let harness: HeadlessChatHarness
        let task: AgentTask
        let run: TaskRun
        let owner: RuntimeExecutionOwner
        let docker = StatefulFakeDocker()
        let host = HostRunner()
        let scope = RuntimeSettlementExecutionScope(mayLaunch: true)
        let name: String

        /// Not the Docker in use, which the fake calls `/fake.sock`.
        nonisolated static let endpoint = "unix:///of-the-run.sock"

        init(
            endpoint: String? = Fixture.endpoint, environment changed: (inout WorkspaceExecutionEnvironment) -> Void = { _ in }
        ) async throws {
            harness = try HeadlessChatHarness(persistentStore: true)
            task = harness.makeTask(runtime: .claudeCode, goal: "Run", model: "test")
            task.testCommand = Self.command
            try harness.context.save()
            owner = try #require(RuntimeExecutionOwner.acquire(task: task, context: harness.context, maxRunSeconds: 60))
            run = TaskRun(task: task)
            harness.context.insert(run)
            try owner.bind(run: run)
            let folder = harness.workspaceURL.path
            var environment = WorkspaceExecutionEnvironment(id: "test", kind: .dockerImage, displayName: "Test", image: "project:1")
            environment.mounts = [.init(hostPath: folder, containerPath: "/workspace", access: .readWrite, role: .workspace)]
            environment.setupCommands = [.init(phase: .create, group: "test", arguments: ["/bin/sh", "-c", "install"])]
            changed(&environment)
            for service in environment.companionServices ?? [] { docker.images[service.image] = .init(id: "sha256:\(service.name)") }
            docker.images["project:1"] = .init(id: "sha256:one")
            let runtime = docker.runtime
            let runner = AgentRuntimeProcessRunner(dockerRuntimeProvider: { runtime })
            runner.workspaceContainerService = WorkspaceContainerService(runner: docker)
            runner.configureExecutionOwner(owner)
            var policy = AgentRuntimeExecutionPolicy.default
            policy.localDockerEndpoint = endpoint
            let refused = await runner.prepareWorkspaceContainer(for: AgentRuntimeProcessLaunchPlan(
                runtime: .claudeCode, executablePath: "/usr/bin/false", arguments: [], currentDirectory: folder, environment: [:],
                browserShimDirectory: nil, providerVersion: nil, parsesJSONLines: false, executionEnvironment: environment
            ), context: AgentRuntimeProcessLaunchContext(
                prompt: "Run", task: task, workspacePath: folder, executablePath: "/usr/bin/false", providerHomeDirectory: "",
                permissionPolicy: .restricted, executionPolicy: policy, permissionManifest: nil, timeoutSeconds: 5
            ))
            #expect(refused == nil)
            name = try #require(owner.record.preparationContainers?.first?.name)
            await AgentRuntimeProcessRunner.stopWorkspaceContainer(
                name, localEndpoint: owner.record.preparationContainers?.first?.endpoint, runtime: runtime, runner: docker, owner: owner
            )
            #expect(docker.containers[name]?.isRunning == false && owner.record.preparationContainers == nil)
            docker.forgetCalls()
            scope.executionOwner = owner
        }

        /// What the check talks to in place of `docker` itself.
        var checkRunner: (any BinaryRunner)?

        var containerRunner: WorkspaceContainerValidationRunner {
            let runtime = docker.runtime
            return WorkspaceContainerValidationRunner(
                service: WorkspaceContainerService(runner: checkRunner ?? docker), dockerRuntime: { runtime }
            )
        }

        func runTests(in scope: RuntimeSettlementExecutionScope?) async -> ValidationResult {
            await RuntimeSettlementExecutionScope.$current.withValue(scope) {
                await ValidationService.runTests(task: task, run: run, commandRunner: host, containerRunner: containerRunner)
            }
        }
        func runTests() async -> ValidationResult { await runTests(in: scope) }

        static func plan(also others: [TaskValidationAssertion] = []) -> TaskPlanPayload {
            TaskPlanPayload(
                title: "Proof", goal: "Prove it", steps: [TaskPlanPayloadStep(id: "verify", title: "Verify")],
                validationContract: TaskValidationContract(assertions: [
                    TaskValidationAssertion(id: "tests", description: "Tests pass", method: .command, command: command)
                ] + others)
            )
        }

        func runContract(also others: [TaskValidationAssertion] = []) async -> TaskValidationContractEvaluation {
            let plan = Self.plan(also: others)
            return await RuntimeSettlementExecutionScope.$current.withValue(scope) {
                await ValidationService.runContract(
                    task: task, plan: plan, run: run, modelContext: harness.context,
                    workspacePath: harness.workspaceURL.path, commandRunner: host, containerRunner: containerRunner
                )
            }
        }

        /// Nothing was made, downloaded or started again, and no hold is left.
        func madeNothing() -> Bool {
            docker.count("create") == 0 && docker.count("pull") == 0 && docker.count("build") == 0 && docker.count("rm") == 0
        }
        func isAtRest() -> Bool {
            docker.containers.values.allSatisfy { !$0.isRunning } && owner.record.preparationContainers == nil
                && scope.toolsStopped && scope.localWorkStopped
        }
        func end() { owner.finish(); harness.cleanup() }
    }

    private func notRunMessage(_ result: ValidationResult) -> String? {
        guard case .notRun(let message) = result, message.contains("did not run") else { return nil }
        return message
    }

    // MARK: - In the container

    @Test("A container task's test command runs in the container its run used, and never on the Mac")
    func testsRunInTheContainer() async throws {
        let f = try await Fixture(); defer { f.end() }
        f.docker.onExec = { _ in StatefulFakeDocker.ok("focused pass") }
        guard case .passed(let details) = await f.runTests() else { Issue.record("The check did not pass"); return }
        #expect(details.contains("focused pass"))
        #expect(f.docker.calls.contains(["exec", "--workdir", "/workspace", f.name, "sh", "-c", Fixture.command]))
        #expect(await f.host.commands.isEmpty)
        #expect(f.madeNothing() && f.isAtRest())
        // The project's setup ran when the container was made, not again.
        #expect(f.docker.commands() == [Fixture.command])
        // Nothing of this Mac's environment is handed on.
        #expect(!f.docker.calls.contains { $0.first == "exec" && ($0.contains("--env") || $0.contains("-e")) })
    }

    @Test("A plan's command check runs in the container too")
    func contractRunsInTheContainer() async throws {
        let f = try await Fixture(); defer { f.end() }
        #expect(await f.runContract().canComplete)
        #expect(f.docker.commands() == [Fixture.command])
        #expect(await f.host.commands.isEmpty && f.madeNothing() && f.isAtRest())
    }

    @Test("A check may name the project's folder as the container calls it, and only a container check may")
    func pathsInTheContainer() async throws {
        let f = try await Fixture(); defer { f.end() }
        let command = "swift test --package-path /workspace/core"
        let also = TaskValidationAssertion(id: "core", description: "The core passes", method: .command, command: command)
        f.task.testCommand = command
        guard case .passed = await f.runTests() else { Issue.record("The check did not pass"); return }
        #expect(await f.runContract(also: [also]).canComplete)
        #expect(f.docker.commands().filter { $0 == command }.count == 2)
        f.docker.forgetCalls()

        // Another folder of the container is as little the project as on the Mac.
        f.task.testCommand = "swift test --package-path /workspace/../etc"
        guard case .error = await f.runTests() else { Issue.record("The path was allowed"); return }
        // On the Mac the container's name for the folder means nothing.
        f.task.testCommand = command
        f.run.executionEnvironmentSnapshotJSON = ExecutionEnvironmentStore.encodeSnapshot(.host)
        guard case .error = await f.runTests() else { Issue.record("The path was allowed"); return }
        #expect(await f.runContract(also: [also]).failedRequiredAssertionIDs.contains("core"))
        #expect(await !f.host.commands.contains(command))
        #expect(f.docker.commands().isEmpty)
    }

    /// As a worktree with submodules is: worked on at its path on the Mac, and
    /// also at the path the project's definition names.
    @Test("A check may use each path the project's folder has in the container")
    func folderMountedTwice() async throws {
        let f = try await Fixture(environment: {
            let folder = $0.mounts[0].hostPath
            $0.mounts = [
                .init(hostPath: folder, containerPath: folder, access: .readWrite, role: .workspace),
                .init(hostPath: folder, containerPath: "/workspace", access: .readOnly, role: .additionalPath),
                .init(hostPath: folder + "-other", containerPath: "/other", access: .readOnly, role: .additionalPath)
            ]
        }); defer { f.end() }
        for command in ["swift test --package-path /workspace/core", "swift test --package-path \(f.harness.workspaceURL.path)/core"] {
            f.task.testCommand = command
            guard case .passed = await f.runTests() else { Issue.record("The check did not pass: \(command)"); continue }
            #expect(await f.runContract(also: [.init(id: "core", description: "The core passes", method: .command, command: command)]).canComplete)
            #expect(f.docker.commands().filter { $0 == command }.count == 2)
        }
        // A folder that is not the project's stays out.
        f.task.testCommand = "swift test --package-path /other"
        guard case .error = await f.runTests() else { Issue.record("The path was allowed"); return }
        #expect(await f.host.commands.isEmpty)
    }

    @Test("A container path in a check is no failure when the check cannot run", arguments: [true, false])
    func pathsWithoutTheContainer(recordIsReadable: Bool) async throws {
        let f = try await Fixture(); defer { f.end() }
        if recordIsReadable {
            // The run worked in a folder that is not the one to check.
            var environment = try #require(ExecutionEnvironmentStore.decode(f.run.executionEnvironmentSnapshotJSON))
            environment.mounts[0].hostPath += "-copy"
            f.run.executionEnvironmentSnapshotJSON = ExecutionEnvironmentStore.encodeSnapshot(environment)
        } else {
            f.run.executionEnvironmentSnapshotJSON = #"{"kind":"of a newer ASTRA"}"#
        }
        let command = "swift test --package-path /workspace/core"
        f.task.testCommand = command
        #expect(notRunMessage(await f.runTests()) != nil)
        let contract = await f.runContract(also: [.init(id: "core", description: "The core passes", method: .command, command: command)])
        #expect(!contract.canComplete && contract.couldNotBeChecked && corrections(f).isEmpty)
        #expect(await f.host.commands.isEmpty && f.docker.calls.isEmpty)
    }

    @Test("A container made from a copy of the run's container is not the run's")
    func committedReplacement() async throws {
        let f = try await Fixture(); defer { f.end() }
        // `docker commit` keeps the labels and the setup's mark, so only the image differs.
        f.docker.images["copy:1"] = .init(id: "sha256:copy")
        f.docker.containers[f.name]?.image = "sha256:copy"
        #expect(notRunMessage(await f.runTests()) != nil)
        let contract = await f.runContract()
        #expect(!contract.canComplete && contract.couldNotBeChecked)
        #expect(f.docker.count("start") == 0 && f.docker.count("exec") == 0 && f.madeNothing() && f.isAtRest())
        #expect(await f.host.commands.isEmpty)
    }

    @Test("A command that fails in the container is a failed check, with its output")
    func failureInTheContainer() async throws {
        let f = try await Fixture(); defer { f.end() }
        f.docker.onExec = { _ in StatefulFakeDocker.failed("two tests failed", code: 3) }
        guard case .failed(let details) = await f.runTests() else { Issue.record("The check did not fail"); return }
        #expect(details.contains("two tests failed"))
        let contract = await f.runContract()
        #expect(contract.outcome == .failed && !contract.canComplete && !contract.couldNotBeChecked)
        #expect(contract.summary.hasPrefix("Validation contract failed: 1 required assertion did not pass."))
        #expect(TaskCompletionPolicy.decide(validationContract: contract).typedStopReason == .validationContractFailed)
        #expect(corrections(f) == ["tests"])
        let payload = try assertionPayload(f)
        #expect(payload.reason == "command_failed" && payload.exitCode == 3)
        #expect(await f.host.commands.isEmpty && f.isAtRest())
    }

    @Test("What the run recorded decides, also when the task has gone back to the Mac since")
    func recordedEnvironmentDecides() async throws {
        let f = try await Fixture(); defer { f.end() }
        f.task.executionEnvironmentSnapshotJSON = ExecutionEnvironmentStore.encode(.host)
        guard case .passed = await f.runTests() else { Issue.record("The check did not pass"); return }
        #expect(await f.host.commands.isEmpty)
        #expect(f.docker.commands() == [Fixture.command])
    }

    @Test("A record that cannot be read is not taken for the Mac")
    func unreadableRecord() async throws {
        let f = try await Fixture(); defer { f.end() }
        f.run.executionEnvironmentSnapshotJSON = #"{"kind":"of a newer ASTRA"}"#
        #expect(notRunMessage(await f.runTests()) != nil)
        #expect(await f.host.commands.isEmpty && f.docker.calls.isEmpty)
    }

    @Test("A run that does not say where it worked is not taken for one on the Mac", arguments: [nil, " \n"])
    func missingRecord(_ record: String?) async throws {
        let f = try await Fixture(); defer { f.end() }
        f.run.executionEnvironmentSnapshotJSON = record
        f.task.executionEnvironmentSnapshotJSON = ExecutionEnvironmentStore.encodeSnapshot(.host)
        #expect(notRunMessage(await f.runTests()) != nil)
        #expect(await f.host.commands.isEmpty && f.docker.calls.isEmpty)
    }

    @Test("The check asks the Docker its run used, not the one in use now")
    func usesTheDockerOfTheRun() async throws {
        let f = try await Fixture(); defer { f.end() }
        let saved = try RuntimeExecutionOwner.existing(task: f.task, context: f.harness.context)?.runContainer
        #expect(saved == RuntimeRunContainer(endpoint: Fixture.endpoint, imageID: "sha256:one"))
        guard case .passed = await f.runTests() else { Issue.record("The check did not pass"); return }
        #expect(f.docker.count("context") == 0)
        let asked = f.docker.environments.suffix(f.docker.calls.count)
        #expect(!asked.isEmpty && asked.allSatisfy { $0["DOCKER_HOST"] == Fixture.endpoint })
    }

    @Test("Without a record of the run's Docker, no other one is asked")
    func unknownDocker() async throws {
        let f = try await Fixture(endpoint: nil); defer { f.end() }
        #expect(notRunMessage(await f.runTests()) != nil)
        #expect(await f.host.commands.isEmpty && f.docker.calls.isEmpty)
    }

    @Test("An image built again under the same name does not keep the run's container from its check")
    func imageBuiltAgain() async throws {
        let f = try await Fixture(); defer { f.end() }
        f.docker.images = ["<none>": .init(id: "sha256:one"), "project:1": .init(id: "sha256:two")]
        guard case .passed = await f.runTests() else { Issue.record("The check did not pass"); return }
        #expect(f.docker.commands() == [Fixture.command] && f.madeNothing() && f.isAtRest())
        #expect(await f.host.commands.isEmpty)
    }

    // MARK: - No container

    enum Obstacle: CaseIterable, Sendable { case containerGone, otherContainer, imageGone, dockerDown, doesNotStart }

    @Test("Without the run's container the check says that it did not run, and nothing is made for it", arguments: Obstacle.allCases)
    func containerUnavailable(_ obstacle: Obstacle) async throws {
        let f = try await Fixture(); defer { f.end() }
        switch obstacle {
        case .containerGone: f.docker.containers = [:]
        case .otherContainer: f.docker.containers[f.name]?.labels["com.coral.astra.plan"] = "another"
        case .imageGone: f.docker.images = [:]
        case .dockerDown: f.docker.isDown = true
        case .doesNotStart: f.docker.onStart = { _ in StatefulFakeDocker.failed("port is in use") }
        }
        #expect(notRunMessage(await f.runTests()) != nil)
        let contract = await f.runContract()
        #expect(contract.outcome == .failed && !contract.canComplete && contract.couldNotBeChecked)
        let payload = try assertionPayload(f, TaskValidationEventTypes.assertionSkipped)
        #expect(payload.reason == ValidationService.containerUnavailableReason && payload.exitCode == nil)
        #expect(payload.summary.contains("did not run"))
        #expect(await f.host.commands.isEmpty)
        #expect(f.docker.commands().isEmpty && f.madeNothing() && f.isAtRest())
    }

    @Test("A plan whose check did not run asks for a review: no failed check, and no correction of the work")
    func notCheckedIsNotAFailure() async throws {
        let f = try await Fixture(); defer { f.end() }
        f.docker.containers = [:]
        let contract = await f.runContract()
        #expect(contract.summary.hasPrefix("The result could not be checked, so it needs your review. The check did not run"))
        #expect(!contract.summary.contains("failed") && !contract.summary.contains("did not pass"))
        #expect(corrections(f).isEmpty)
        #expect(!f.task.events.contains { $0.type == TaskValidationEventTypes.assertionFailed })

        // As the settlement records it.
        f.run.typedStopReason = TaskCompletionPolicy.decide(validationContract: contract).typedStopReason
        let mission = try mission(f)
        #expect(mission.correction == nil)
        #expect(mission.statusTitle == "Could not be checked" && mission.tone == .attention)
    }

    @Test("Beside a check that failed, one that did not run is told apart and only the failure asks for a correction")
    func failedAndNotChecked() async throws {
        let f = try await Fixture(); defer { f.end() }
        f.docker.containers = [:]
        let contract = await f.runContract(also: [
            TaskValidationAssertion(id: "report", description: "A report", method: .artifact, path: "missing-report.txt")
        ])
        #expect(!contract.canComplete && !contract.couldNotBeChecked)
        #expect(contract.summary.hasPrefix(
            "Validation contract failed: 1 required assertion did not pass. 1 more could not be checked. The check did not run"
        ))
        #expect(TaskCompletionPolicy.decide(validationContract: contract).typedStopReason == .validationContractFailed)
        #expect(corrections(f) == ["report"])
        #expect(try mission(f).statusTitle != "Could not be checked")
    }

    @Test("A finished plan whose check did not run is not accepted, waits for a review and is not labelled Failed")
    func planSettlement() async throws {
        let f = try await Fixture(); defer { f.end() }
        f.run.executionEnvironmentSnapshotJSON = #"{"kind":"of a newer ASTRA"}"#
        f.run.status = .completed
        f.task.status = .completed
        let accepted = await RuntimeSettlementExecutionScope.$current.withValue(f.scope) {
            await ApprovedPlanRuntimeSettlement.validateApprovedPlanContractForFinalCompletion(
                task: f.task, plan: Fixture.plan(), workspacePath: f.harness.workspaceURL.path, modelContext: f.harness.context,
                verifierRuntime: AgentUtilityRuntimeConfiguration(runtime: .claudeCode, model: "test")
            )
        }
        #expect(!accepted)
        // Recorded as not accepted, so that nothing chained to it starts.
        #expect(f.run.status == .failed && f.run.typedStopReason == ValidationService.notCheckedStopReason)
        #expect(TaskPresentationState.failedRunLabel(stopReason: f.run.stopReason) == "Could not be checked")
        #expect(f.task.status == .pendingUser)
        #expect(f.task.events.contains {
            $0.type == TaskEventTypes.System.info.rawValue && $0.payload.hasPrefix("The result could not be checked")
        })
    }

    /// A container that ends while its command runs.
    private struct EndingContainer: BinaryRunner {
        let docker: StatefulFakeDocker
        let name: String
        func run(path: String, args: [String], timeout: TimeInterval, environment: [String: String]?, stdin: Data?) async -> RunResult {
            await run(path: path, args: args, timeout: timeout, environment: environment)
        }
        func run(path: String, args: [String], timeout: TimeInterval, environment: [String: String]?) async -> RunResult {
            let result = await docker.run(path: path, args: args, timeout: timeout, environment: environment)
            guard args.last == Fixture.command else { return result }
            docker.containers[name]?.isRunning = false
            return StatefulFakeDocker.failed("", code: 137)
        }
    }

    @Test("A service that does not start again is told as such, and the command does not run")
    func serviceDoesNotStart() async throws {
        let f = try await Fixture { $0.companionServices = [.init(name: "db", image: "postgres:16")] }; defer { f.end() }
        let database = f.name + ".db"
        #expect(f.docker.containers[database]?.isRunning == false)
        f.docker.onStart = { $0 == database ? StatefulFakeDocker.failed("port is in use") : StatefulFakeDocker.ok() }
        #expect(notRunMessage(await f.runTests())?.contains("db: ") == true)
        #expect(f.docker.commands().isEmpty && f.isAtRest())
        #expect(await f.host.commands.isEmpty)
    }

    @Test("A service keeps its container and its data when its image's name means another image by now")
    func serviceImageMoved() async throws {
        let f = try await Fixture { $0.companionServices = [.init(name: "db", image: "postgres:16")] }; defer { f.end() }
        f.docker.images["postgres:16"] = .init(id: "sha256:newer")
        guard case .passed = await f.runTests() else { Issue.record("The check did not pass"); return }
        #expect(f.docker.containers[f.name + ".db"]?.image == "sha256:db")
        #expect(f.docker.commands() == [Fixture.command] && f.madeNothing() && f.isAtRest())
    }

    enum ServiceObstacle: CaseIterable, Sendable { case gone, another, recreated, networkLost }

    @Test("A check never makes, replaces or removes a service", arguments: ServiceObstacle.allCases)
    func serviceUnavailable(_ obstacle: ServiceObstacle) async throws {
        let f = try await Fixture { $0.companionServices = [.init(name: "db", image: "postgres:16")] }; defer { f.end() }
        let database = f.name + ".db"
        switch obstacle {
        case .gone: f.docker.containers[database] = nil
        case .another: f.docker.containers[database]?.labels["com.coral.astra.plan"] = "another"
        // As another tool does it: a newer image, no data, and the labels ASTRA gave the old one.
        case .recreated: f.docker.containers[database]?.image = "sha256:newer"
        case .networkLost:
            f.docker.onStart = { $0 == database ? StatefulFakeDocker.failed("network 7 not found") : StatefulFakeDocker.ok() }
        }
        #expect(notRunMessage(await f.runTests())?.contains("db: ") == true)
        #expect((f.docker.containers[database] == nil) == (obstacle == .gone))
        #expect(f.docker.commands().isEmpty && f.madeNothing() && f.isAtRest())
        #expect(await f.host.commands.isEmpty)
    }

    /// Docker, with a service that goes away right after its image was read.
    private struct VanishingService: BinaryRunner {
        let docker: StatefulFakeDocker
        let name: String
        func run(path: String, args: [String], timeout: TimeInterval, environment: [String: String]?) async -> RunResult {
            let result = await docker.run(path: path, args: args, timeout: timeout, environment: environment)
            if args.contains("{{.Config.Image}}") { docker.containers[name] = nil }
            return result
        }
        func run(path: String, args: [String], timeout: TimeInterval, environment: [String: String]?, stdin: Data?) async -> RunResult {
            await run(path: path, args: args, timeout: timeout, environment: environment)
        }
    }

    @Test("A service that goes away while it is looked at is not made again")
    func serviceVanishes() async throws {
        let f = try await Fixture { $0.companionServices = [.init(name: "db", image: "postgres:16")] }; defer { f.end() }
        f.checkRunner = VanishingService(docker: f.docker, name: f.name + ".db")
        #expect(notRunMessage(await f.runTests())?.contains("db: ") == true)
        #expect(f.docker.containers[f.name + ".db"] == nil)
        #expect(f.docker.commands().isEmpty && f.madeNothing() && f.isAtRest())
    }

    @Test("The command waits for a service that is still coming up, and does without one that never calls itself healthy")
    func waitsForServices() async throws {
        let f = try await Fixture { $0.companionServices = [.init(name: "db", image: "postgres:16")] }; defer { f.end() }
        var runner = f.containerRunner
        runner.service.healthWait = .init(checks: 3, interval: .zero, limit: .seconds(60))
        f.docker.health = { _ in "starting" }
        let result = await RuntimeSettlementExecutionScope.$current.withValue(f.scope) {
            await ValidationService.runTests(task: f.task, run: f.run, commandRunner: f.host, containerRunner: runner)
        }
        guard case .passed = result else { Issue.record("The check did not pass"); return }
        let asked = f.docker.calls.filter { $0.contains { $0.contains(".State.Health") } }.count
        #expect(asked == 4)
        #expect(f.docker.commands() == [Fixture.command] && f.isAtRest())
    }

    @Test("A start command that failed is named beside a failed check")
    func startCommandFails() async throws {
        let f = try await Fixture {
            $0.setupCommands?.append(.init(phase: .start, group: "test", arguments: ["/bin/sh", "-c", "serve"]))
        }; defer { f.end() }
        f.docker.onExec = { _ in StatefulFakeDocker.failed("refused") }
        guard case .failed(let details) = await f.runTests() else { Issue.record("The check did not fail"); return }
        #expect(details.contains("start command failed: serve"))
        #expect(f.isAtRest())
    }

    @Test("A folder the run worked in and that is gone is not checked as an empty one")
    func folderIsGone() async throws {
        let f = try await Fixture(); defer { f.end() }
        let scope = f.scope
        let environment = ExecutionEnvironmentStore.decode(f.run.executionEnvironmentSnapshotJSON)
        let elsewhere = f.harness.workspaceURL.deletingLastPathComponent().path
        let other = await RuntimeSettlementExecutionScope.$current.withValue(scope) {
            await f.containerRunner.run(
                command: Fixture.command, workingDirectory: elsewhere, environment: environment, taskID: f.task.id
            )
        }
        #expect(other.couldNotRun?.contains("folder this run worked in") == true)
        try FileManager.default.removeItem(at: f.harness.workspaceURL)
        #expect(notRunMessage(await f.runTests()) != nil)
        #expect(f.docker.calls.isEmpty)
        #expect(await f.host.commands.isEmpty)
    }

    @Test("A container that ends during the command is not a failed check")
    func containerEndsDuringTheCommand() async throws {
        let f = try await Fixture(); defer { f.end() }
        var runner = f.containerRunner
        runner.service = WorkspaceContainerService(runner: EndingContainer(docker: f.docker, name: f.name))
        let result = await RuntimeSettlementExecutionScope.$current.withValue(f.scope) {
            await ValidationService.runTests(task: f.task, run: f.run, commandRunner: f.host, containerRunner: runner)
        }
        #expect(notRunMessage(result)?.contains("stopped before the command finished") == true)
        #expect(await f.host.commands.isEmpty && f.isAtRest())
    }

    /// Holds a check's command in the container until the test lets it go on.
    private actor Gate {
        private(set) var isReached = false
        private var isOpen = false
        private var waiting: CheckedContinuation<Void, Never>?
        func pass() async {
            isReached = true
            guard !isOpen else { return }
            await withCheckedContinuation { waiting = $0 }
        }
        func open() { isOpen = true; waiting?.resume(); waiting = nil }
    }

    private struct HeldCommand: BinaryRunner {
        let docker: StatefulFakeDocker
        let gate: Gate
        func run(path: String, args: [String], timeout: TimeInterval, environment: [String: String]?, stdin: Data?) async -> RunResult {
            await run(path: path, args: args, timeout: timeout, environment: environment)
        }
        func run(path: String, args: [String], timeout: TimeInterval, environment: [String: String]?) async -> RunResult {
            if args.first == "exec", args.last == Fixture.command { await gate.pass() }
            return await docker.run(path: path, args: args, timeout: timeout, environment: environment)
        }
    }

    /// A plan is checked when its task and run are over already, so their
    /// status does not tell a clean-up that the container is in use.
    @Test("A clean-up that starts during a check waits for the command's result", arguments: [false, true])
    func cleanUpDuringTheCheck(taskIsDone: Bool) async throws {
        let f = try await Fixture(); defer { f.end() }
        f.task.status = .completed
        f.task.isDone = taskIsDone
        f.run.status = .completed
        #expect(WorkspaceContainerCleanup.use(ofTask: f.task.id, in: f.harness.context) == (taskIsDone ? .finished : .idle))
        let gate = Gate()
        f.checkRunner = HeldCommand(docker: f.docker, gate: gate)
        let check = Task { await f.runContract() }
        while await !gate.isReached { await Task.yield() }

        var cleanup = WorkspaceContainerCleanup(runner: f.docker)
        let (runtime, context) = (f.docker.runtime, f.harness.context)
        cleanup.localDocker = { runtime }
        let sweep = Task { [cleanup] in await cleanup.sweep { WorkspaceContainerCleanup.use(ofTask: $0, in: context) } }
        let turn = WorkspaceContainerService.containerLock(f.name)
        // Ends too when the clean-up does not wait, so that this fails and does not hang.
        while await DockerImageBuildLock.shared.waiterCountForTesting(image: turn) == 0,
              f.docker.count("stop") + f.docker.count("rm") == 0 { await Task.yield() }
        #expect(f.docker.count("stop") == 0 && f.docker.count("rm") == 0)
        #expect(f.docker.containers[f.name]?.isRunning == true)

        await gate.open()
        #expect(await check.value.canComplete)
        await sweep.value
        #expect(await f.host.commands.isEmpty && f.isAtRest())
        // The clean-up did look at this container, and had its turn afterwards.
        #expect((f.docker.containers[f.name] == nil) == taskIsDone)
    }

    @Test("A stop that Docker does not confirm keeps the checkout reserved, by the container and not by the check")
    func unconfirmedStop() async throws {
        let f = try await Fixture(); defer { f.end() }
        f.docker.onExec = { [unowned docker = f.docker] _ in docker.isDown = true; return StatefulFakeDocker.ok() }
        _ = await f.runTests()
        #expect(f.owner.record.preparationContainers?.map(\.name) == [f.name])
        #expect(f.scope.toolsStopped && f.scope.localWorkStopped)
        #expect(await f.host.commands.isEmpty)
        f.docker.isDown = false
    }

    @Test("Without the run's settlement, or after it was cancelled, nothing starts")
    func needsTheSettlement() async throws {
        let f = try await Fixture(); defer { f.end() }
        #expect(notRunMessage(await f.runTests(in: nil)) != nil)
        #expect(notRunMessage(await f.runTests(in: RuntimeSettlementExecutionScope(mayLaunch: true))) != nil)
        let blocked = RuntimeSettlementExecutionScope(mayLaunch: false)
        blocked.executionOwner = f.owner
        #expect(notRunMessage(await f.runTests(in: blocked)) != nil)
        f.scope.cancel()
        #expect(notRunMessage(await f.runTests()) != nil)
        #expect(await f.host.commands.isEmpty)
        #expect(f.docker.calls.isEmpty)
    }

    @Test("Cancelling the settlement ends the check and stops the container")
    func cancellation() async throws {
        let f = try await Fixture(); defer { f.end() }
        f.docker.workTime = .seconds(600)
        let check = Task { await f.runTests() }
        while f.docker.commands().isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        #expect(f.docker.containers[f.name]?.isRunning == true)
        // Named before the command ran, so that a crash here would not lose it.
        #expect(f.owner.record.preparationContainers?.map(\.name) == [f.name])
        f.scope.cancel()
        #expect(notRunMessage(await check.value) != nil)
        #expect(await f.host.commands.isEmpty && f.isAtRest())
    }

    @Test("A task whose agent runs inside the container leaves none to check in")
    func providerInsideTheContainer() async throws {
        let f = try await Fixture(); defer { f.end() }
        var environment = ExecutionEnvironmentStore.decode(f.run.executionEnvironmentSnapshotJSON)
        environment.providerPlacement = .container
        f.run.executionEnvironmentSnapshotJSON = ExecutionEnvironmentStore.encodeSnapshot(environment)
        #expect(!environment.workspaceCommandsRunInsideContainer)
        #expect(notRunMessage(await f.runTests()) != nil)
        #expect(await f.host.commands.isEmpty && f.docker.calls.isEmpty)
    }

    @Test("A container task without a recorded run does not go to the Mac")
    func noRecordedRun() async throws {
        let f = try await Fixture(); defer { f.end() }
        f.task.executionEnvironmentSnapshotJSON = ExecutionEnvironmentStore.encode(WorkspaceExecutionEnvironment(
            id: "test", kind: .dockerImage, displayName: "Test", image: "project:1"
        ))
        let result = await RuntimeSettlementExecutionScope.$current.withValue(f.scope) {
            await ValidationService.runTests(task: f.task, commandRunner: f.host, containerRunner: f.containerRunner)
        }
        #expect(notRunMessage(result) != nil)
        #expect(await f.host.commands.isEmpty && f.docker.commands().isEmpty && f.madeNothing())
    }

    // MARK: - On the Mac

    @Test("A Host run's checks run on the Mac as before and ask Docker nothing, also when the task moved to a container since")
    func hostIsUnchanged() async throws {
        let f = try await Fixture(); defer { f.end() }
        f.task.executionEnvironmentSnapshotJSON = f.run.executionEnvironmentSnapshotJSON
        f.run.executionEnvironmentSnapshotJSON = ExecutionEnvironmentStore.encodeSnapshot(.host)
        guard case .passed(let details) = await f.runTests(in: nil) else { Issue.record("The check did not pass"); return }
        #expect(details.contains("ran on the Mac"))
        #expect(await f.runContract().canComplete)
        #expect(await f.host.commands == [Fixture.command, Fixture.command])
        #expect(f.docker.calls.isEmpty)
    }

    private func assertionPayload(
        _ f: Fixture, _ type: String = TaskValidationEventTypes.assertionFailed
    ) throws -> TaskValidationAssertionEventPayload {
        let event = try #require(f.task.events.first { $0.type == type })
        return try JSONDecoder().decode(TaskValidationAssertionEventPayload.self, from: Data(event.payload.utf8))
    }

    private func corrections(_ f: Fixture) -> [String] {
        TaskCorrectiveWorkQueries.openCorrectiveSteps(for: f.task).map(\.payload.failedAssertionID)
    }

    private func mission(_ f: Fixture) throws -> MissionControlPresentation {
        TaskContextStateManager.refresh(task: f.task)
        let state = TaskContextStateManager.load(taskFolder: TaskWorkspaceAccess(task: f.task).taskFolder)
        return try #require(MissionControlPresentation.build(task: f.task, planState: .empty, state: state))
    }
}
