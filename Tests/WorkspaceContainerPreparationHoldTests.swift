import Foundation
import SwiftData
import Testing
import ASTRACore
import ASTRAModels
import ASTRAPersistence
@testable import ASTRA

/// Project code can run in a container before any provider exists. The
/// checkout stays reserved until Docker confirms that it no longer does.
@Suite("Workspace container preparation hold", .serialized)
@MainActor
struct WorkspaceContainerPreparationHoldTests {
    private func environment(_ folder: String, setup: [String] = [], start: [String] = []) -> WorkspaceExecutionEnvironment {
        var environment = WorkspaceExecutionEnvironment(id: "test", kind: .dockerImage, displayName: "Test", image: "project:1")
        environment.mounts = [.init(hostPath: folder, containerPath: "/workspace", access: .readWrite, role: .workspace)]
        environment.setupCommands = setup.map { .init(phase: .create, group: "test", arguments: ["/bin/sh", "-c", $0]) }
            + start.map { .init(phase: .start, group: "test", arguments: ["/bin/sh", "-c", $0]) }
        return environment
    }

    private func prepare(
        _ runner: AgentRuntimeProcessRunner, task: AgentTask, folder: String, _ environment: WorkspaceExecutionEnvironment
    ) async -> AgentProcessResult? {
        await runner.prepareWorkspaceContainer(for: AgentRuntimeProcessLaunchPlan(
            runtime: .claudeCode, executablePath: "/usr/bin/false", arguments: [], currentDirectory: folder, environment: [:],
            browserShimDirectory: nil, providerVersion: nil, parsesJSONLines: false, executionEnvironment: environment
        ), context: AgentRuntimeProcessLaunchContext(
            prompt: "Run", task: task, workspacePath: folder, executablePath: "/usr/bin/false",
            providerHomeDirectory: "", permissionPolicy: .restricted, executionPolicy: .default, permissionManifest: nil, timeoutSeconds: 5
        ))
    }

    private func runner(_ docker: StatefulFakeDocker, owner: RuntimeExecutionOwner) -> AgentRuntimeProcessRunner {
        let runtime = docker.runtime
        let runner = AgentRuntimeProcessRunner(dockerRuntimeProvider: { runtime })
        runner.workspaceContainerService = WorkspaceContainerService(runner: docker)
        runner.configureExecutionOwner(owner)
        return runner
    }

    @Test("A setup that Docker does not confirm stopped keeps the checkout reserved until Docker answers")
    func unconfirmedSetup() async throws {
        let h = try HeadlessChatHarness(persistentStore: true); defer { h.cleanup() }
        let task = h.makeTask(runtime: .claudeCode, goal: "Run", model: "test")
        try h.context.save()
        let owner = try #require(RuntimeExecutionOwner.acquire(task: task, context: h.context, maxRunSeconds: 60))
        let docker = StatefulFakeDocker()
        docker.images["project:1"] = .init(id: "sha256:one")
        docker.onExec = { [unowned docker] _ in
            docker.isDown = true
            return StatefulFakeDocker.failed("interrupted")
        }
        let folder = h.workspaceURL.path
        #expect(await prepare(runner(docker, owner: owner), task: task, folder: folder, environment(folder, setup: ["install"])) != nil)
        #expect(owner.record.preparationContainers?.count == 1)
        owner.finish()

        let store = RuntimeExecutionOwner.store(in: h.context)
        let held = try #require(store.records().first)
        #expect(held.state == .notStarted && !held.canReplace && RuntimeResourceOwnership.retainsResources(held))
        #expect(RuntimeExecutionOwner.acquire(task: task, context: h.context, maxRunSeconds: 60) == nil)
        // Nor does the person's next message, which may follow an attempt that never launched.
        let followUp = try #require(try TaskTurnRequestRepository.request(
            id: ExecutionRequestSubmissionService.submitFollowUp(message: "Again", for: task, into: h.context).get().requestID, in: h.context
        ))
        #expect(RuntimeExecutionOwner.acquire(task: task, context: h.context, maxRunSeconds: 60, newUserTurn: true, userRequest: followUp) == nil)
        #expect(try store.records().first?.preparationContainers == held.preparationContainers)

        let runtime = docker.runtime
        var cleanup = WorkspaceContainerCleanup(runner: docker)
        cleanup.localDocker = { runtime }
        #expect(await !WorkspaceContainerPreparationRecovery.confirm(in: h.context, cleanup: cleanup))
        docker.isDown = false
        #expect(await WorkspaceContainerPreparationRecovery.confirm(in: h.context, cleanup: cleanup))
        #expect(docker.containers.values.filter(\.isRunning).isEmpty)
        let freed = try #require(store.records().first)
        #expect(freed.canReplace && !RuntimeResourceOwnership.retainsResources(freed))
    }

    @Test("Only the Docker that has the container can say that it stopped, and an unreadable receipt is asked about again")
    func originalDocker() async throws {
        let h = try HeadlessChatHarness(persistentStore: true); defer { h.cleanup() }
        let task = h.makeTask(runtime: .claudeCode, goal: "Run", model: "test")
        try h.context.save()
        let owner = try #require(RuntimeExecutionOwner.acquire(task: task, context: h.context, maxRunSeconds: 60))
        try owner.holdPreparation(container: "astra-task-x", endpoint: "unix:///first.sock", mayRun: true)
        owner.finish()

        let docker = StatefulFakeDocker()
        let runtime = docker.runtime
        var cleanup = WorkspaceContainerCleanup(runner: docker)
        cleanup.localDocker = { DockerContextSnapshot(name: "", endpoint: "unix:///second.sock").pinning(runtime) }
        cleanup.runtime = { nil }
        #expect(await !WorkspaceContainerPreparationRecovery.confirm(in: h.context, cleanup: cleanup))
        #expect(docker.calls.isEmpty)

        cleanup.runtime = { runtime }
        let store = RuntimeExecutionOwner.store(in: h.context)
        let unreadable = store.root.appendingPathComponent(UUID().uuidString + ".json")
        try Data("{".utf8).write(to: unreadable)
        #expect(await !WorkspaceContainerPreparationRecovery.confirm(in: h.context, cleanup: cleanup))
        try FileManager.default.removeItem(at: unreadable)
        #expect(await WorkspaceContainerPreparationRecovery.confirm(in: h.context, cleanup: cleanup))
        // The stop, and the network a Compose project's services would have had.
        #expect(docker.calls.map(\.first) == ["stop", "network"])
        #expect(docker.environments.map { $0["DOCKER_HOST"] } == ["unix:///first.sock", "unix:///first.sock"])
    }

    @Test("A hold taken while Docker was being asked keeps the recovery going")
    func holdTakenDuringAPass() async throws {
        let h = try HeadlessChatHarness(persistentStore: true); defer { h.cleanup() }
        let first = h.makeTask(runtime: .claudeCode, goal: "Run", model: "test")
        let second = h.makeTask(runtime: .claudeCode, goal: "Run too", model: "test")
        try h.context.save()
        let two = try #require(RuntimeExecutionOwner.acquire(task: second, context: h.context, maxRunSeconds: 60, resourceClaims: []))
        let one = try #require(RuntimeExecutionOwner.acquire(task: first, context: h.context, maxRunSeconds: 60, resourceClaims: []))
        try one.holdPreparation(container: "astra-task-x", endpoint: nil, mayRun: true)
        one.finish()

        let docker = StatefulFakeDocker()
        let runtime = docker.runtime
        var cleanup = WorkspaceContainerCleanup(runner: docker)
        cleanup.localDocker = {
            await MainActor.run { try? two.holdPreparation(container: "astra-task-y", endpoint: nil, mayRun: true) }
            return runtime
        }
        #expect(await !WorkspaceContainerPreparationRecovery.confirm(in: h.context, cleanup: cleanup))
        #expect(two.record.preparationContainers?.count == 1)

        try two.holdPreparation(container: "astra-task-y", endpoint: nil, mayRun: false)
        two.finish()
        cleanup.localDocker = { runtime }
        #expect(await WorkspaceContainerPreparationRecovery.confirm(in: h.context, cleanup: cleanup))
    }

    @Test("A preparation another copy of ASTRA runs is not stopped from here")
    func otherCopyOfASTRA() async throws {
        let h = try HeadlessChatHarness(persistentStore: true); defer { h.cleanup() }
        let task = h.makeTask(runtime: .claudeCode, goal: "Run", model: "test")
        try h.context.save()
        let owner = try #require(RuntimeExecutionOwner.acquire(task: task, context: h.context, maxRunSeconds: 60))
        try owner.holdPreparation(container: "astra-task-x", endpoint: nil, mayRun: true)
        owner.finish()
        let store = RuntimeExecutionOwner.store(in: h.context)
        let record = try #require(store.records().first)
        // The lease a worker holds, as another process would.
        let other = try store.acquire(taskID: record.taskID, taskOwnerID: record.taskOwnerID)
        let docker = StatefulFakeDocker()
        let runtime = docker.runtime
        var cleanup = WorkspaceContainerCleanup(runner: docker)
        cleanup.localDocker = { runtime }
        #expect(await !WorkspaceContainerPreparationRecovery.confirm(in: h.context, cleanup: cleanup))
        #expect(docker.calls.isEmpty)
        withExtendedLifetime(other) {}
    }

    @Test("A deleted task's checkout is free once Docker confirms its setup stopped")
    func deletedTask() async throws {
        let h = try HeadlessChatHarness(persistentStore: true); defer { h.cleanup() }
        let task = h.makeTask(runtime: .claudeCode, goal: "Run", model: "test")
        try h.context.save()
        let owner = try #require(RuntimeExecutionOwner.acquire(task: task, context: h.context, maxRunSeconds: 60))
        try owner.holdPreparation(container: "astra-task-x", endpoint: nil, mayRun: true)
        owner.finish()
        h.context.delete(task)
        try h.context.save()
        let store = RuntimeExecutionOwner.store(in: h.context)
        #expect(try store.records().contains(where: RuntimeResourceOwnership.retainsResources))

        let docker = StatefulFakeDocker()
        let runtime = docker.runtime
        var cleanup = WorkspaceContainerCleanup(runner: docker)
        cleanup.localDocker = { runtime }
        #expect(await WorkspaceContainerPreparationRecovery.confirm(in: h.context, cleanup: cleanup))
        #expect(try !store.records().contains(where: RuntimeResourceOwnership.retainsResources))
    }

    @Test("The repeated question outlives whoever started it, and ends once Docker answers")
    func outlivesItsStarter() async throws {
        let docker = StatefulFakeDocker()
        docker.isDown = true
        let runtime = docker.runtime
        var cleanup = WorkspaceContainerCleanup(runner: docker)
        cleanup.localDocker = { runtime }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("astra-hold-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        func begin() throws -> Task<Void, Never> {
            let container = try ModelContainer(for: ASTRASchema.current,
                configurations: [ModelConfiguration(url: root.appendingPathComponent("source.store"))])
            let context = container.mainContext
            let task = AgentTask(title: "Hold", goal: "Hold")
            context.insert(task)
            try context.save()
            let owner = try #require(RuntimeExecutionOwner.acquire(task: task, context: context, maxRunSeconds: 60))
            try owner.holdPreparation(container: "astra-test", endpoint: nil, mayRun: true)
            owner.finish()
            return WorkspaceContainerPreparationRecovery.repeating(in: context, cleanup: cleanup, every: .milliseconds(20))
        }
        let work = try begin()
        for _ in 0..<500 where docker.count("stop") < 3 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(docker.count("stop") >= 3)
        docker.isDown = false
        await work.value
    }

    @Test("A preparation cut short by a quit holds the checkout; Docker's answer or a restart of the Mac ends that")
    func interruptedByAQuit() throws {
        let h = try HeadlessChatHarness(persistentStore: true); defer { h.cleanup() }
        let task = h.makeTask(runtime: .claudeCode, goal: "Run", model: "test")
        var record = RuntimeExecutionOwnerRecord(taskID: task.id, taskOwnerID: task.persistentModelID, ownerID: UUID(), executionID: UUID(),
            runID: UUID(), appProcess: .init(pid: 999_999, startedSeconds: 1, startedMicroseconds: 0), runtime: "claude_code", state: .preparing,
            limits: .init(tokenCeiling: 1000, turnsRemaining: 3, secondsRemaining: 60, tokensSpent: 0, costSpent: 0),
            providerLaunchCount: 0, updatedAt: Date(timeIntervalSinceNow: -60))
        #expect(record.canRecoverPreparation && !RuntimeResourceOwnership.retainsResources(record))
        record.preparationContainers = [.init(name: "astra-task-x", endpoint: nil)]
        #expect(!record.canRecoverPreparation && RuntimeResourceOwnership.retainsResources(record))

        let journal = h.workspaceURL.appendingPathComponent("receipt.json")
        try Data("{}".utf8).write(to: journal)
        let store = RuntimeExecutionOwner.store(in: h.context)
        func verdict(_ bootedAt: Date?) -> RuntimeReservationRelease.Verdict {
            RuntimeReservationRelease.verdict(record, task: task, journal: journal, store: store, context: h.context, bootedAt: bootedAt)
        }
        #expect(verdict(nil) == .held([.container]))
        #expect(verdict(Date(timeIntervalSinceNow: 3_600)) == .release(.hostRestart))
    }

    @Test("A preparation that ends well names its container until the provider starts, and a second launch is not refused for it")
    func confirmedPreparation() async throws {
        let h = try HeadlessChatHarness(persistentStore: true); defer { h.cleanup() }
        let task = h.makeTask(runtime: .claudeCode, goal: "Run", model: "test")
        try h.context.save()
        let owner = try #require(RuntimeExecutionOwner.acquire(task: task, context: h.context, maxRunSeconds: 60))
        defer { owner.finish() }
        let docker = StatefulFakeDocker()
        docker.images["project:1"] = .init(id: "sha256:one")
        let folder = h.workspaceURL.path
        let runner = runner(docker, owner: owner)
        #expect(await prepare(runner, task: task, folder: folder, environment(folder, setup: ["install"])) == nil)
        #expect(owner.record.preparationContainers?.map(\.name) == [DockerWorkspaceMCPProjection.containerName(taskID: task.id)])
        owner.didNotLaunch()
        #expect(!owner.record.canReplace)
        try owner.prepareLaunch()
        #expect(owner.record.state == .launching)
    }

    @Test("A start command that fails is said once, also when it first fails on a later message")
    func laterStartFailure() async throws {
        let h = try HeadlessChatHarness(persistentStore: true); defer { h.cleanup() }
        let task = h.makeTask(runtime: .claudeCode, goal: "Run", model: "test")
        let owner = try #require(RuntimeExecutionOwner.acquire(task: task, context: h.context, maxRunSeconds: 60))
        defer { owner.finish() }
        let docker = StatefulFakeDocker()
        docker.images["project:1"] = .init(id: "sha256:one")
        let folder = h.workspaceURL.path
        let runner = runner(docker, owner: owner)
        func failures() -> Int { owner.savedPayloads(WorkspaceContainerPreparationEvent.eventType).filter { $0.contains("start_failed") }.count }
        let environment = environment(folder, start: ["serve"])
        #expect(await prepare(runner, task: task, folder: folder, environment) == nil)
        #expect(failures() == 0)
        docker.onExec = { _ in StatefulFakeDocker.failed("port 1 is taken") }
        #expect(await prepare(runner, task: task, folder: folder, environment) == nil)
        #expect(failures() == 1)
        docker.onExec = { _ in StatefulFakeDocker.failed("port 2 is taken") }
        #expect(await prepare(runner, task: task, folder: folder, environment) == nil)
        #expect(failures() == 1)

        var connected = environment
        connected.setCredentialProjections([.gcpADC()])
        try h.context.trustingContainerCredential(in: TaskWorkspaceAccess(task: task).codeWorkingDirectory, image: "project:1")
        for _ in 0..<2 { #expect(await prepare(runner, task: task, folder: folder, connected) == nil) }
        #expect(owner.savedPayloads(WorkspaceContainerPreparationEvent.eventType).filter { $0.contains("start_skipped") }.count == 1)
    }
}
