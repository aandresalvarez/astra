import Foundation
import SwiftData
import Testing
import ASTRACore
import ASTRAModels
import ASTRAPersistence
@testable import ASTRA

/// The image of a chosen container is got before any task needs it, and a task
/// sent before that learns what it needs at launch.
@Suite("Background container preparation", .serialized)
@MainActor
struct WorkspaceContainerPreparerTests {
    @Test("Choosing Host stops the build, and choosing Container again starts it afresh")
    func stopAndChooseAgain() async throws {
        let project = try ContainerProjectFixture("F8-dev-container-build"); defer { project.remove() }
        let box = try ContainerBoxHarness(project.path); defer { box.cleanup() }
        box.docker.workTime = .seconds(1)
        await box.open()
        try box.choose("Container")
        try await box.until("the build") { box.docker.count("build") == 1 }
        try box.choose("Host")
        try box.choose("Container")
        box.docker.workTime = .zero
        try await box.until("ready") { box.line == "Run new tasks in · Container · Ready" }
        #expect(box.docker.containers.isEmpty)
    }

    // MARK: - A plain Dockerfile's first launch

    private func settle(
        _ box: ContainerBoxHarness, _ task: AgentTask, copy: AgentTask? = nil, path: DockerImageWorkspace? = .folder("/app"),
        isCancelled: @escaping @Sendable () -> Bool = { false }
    ) async -> (run: TaskRun, failure: AgentRuntimeLaunchPreflightResult?) {
        let run = TaskRun(task: task)
        box.store.context.insert(run)
        let docker = box.docker
        let failure = await AgentRuntimeLaunchPreflight.settleContainerImagePath(
            task: task, launchTask: copy, run: run, modelContext: box.store.context, phase: .run, isCancelled: isCancelled,
            settlement: .init(
                service: .init(runner: docker), connection: .init(runner: docker, runtime: { docker.runtime }),
                paths: ContainerBoxHarness.FixedPath(answer: path)
            )
        )
        return (run, failure)
    }

    private func dockerfileTask(_ box: ContainerBoxHarness) async throws -> AgentTask {
        box.docker.workTime = .seconds(1)
        await box.open()
        try box.choose("Container")
        let task = box.task()
        try box.choose("Host")
        box.docker.workTime = .zero
        #expect(DockerExecutionPlanner.resolveEnvironment(for: task).awaitsImagePath)
        return task
    }

    @Test("A task sent before the image exists learns its folder before the mounts are made")
    func launchSettlesThePath() async throws {
        let project = try ContainerProjectFixture("F2-one-stage"); defer { project.remove() }
        let box = try ContainerBoxHarness(project.path); defer { box.cleanup() }
        let task = try await dockerfileTask(box)
        let copy = AgentTask(title: "Copy", goal: "Copy", workspace: box.workspace)
        copy.executionEnvironmentSnapshotJSON = task.executionEnvironmentSnapshotJSON
        let (run, failure) = await settle(box, task, copy: copy)
        #expect(failure == nil)
        for json in [task.executionEnvironmentSnapshotJSON, copy.executionEnvironmentSnapshotJSON, run.executionEnvironmentSnapshotJSON] {
            #expect(ExecutionEnvironmentStore.decode(json).containerWorkingDirectory == "/app")
            #expect(ExecutionEnvironmentStore.decode(json).imageDigest != nil)
        }
    }

    @Test("A choice changed while the task waits leaves the admitted launch and the run alone")
    func launchSettlesWhatWasAdmitted() async throws {
        let project = try ContainerProjectFixture("F2-one-stage"); defer { project.remove() }
        let box = try ContainerBoxHarness(project.path); defer { box.cleanup() }
        let task = try await dockerfileTask(box)
        let copy = AgentTask(title: "Copy", goal: "Copy", workspace: box.workspace)
        copy.executionEnvironmentSnapshotJSON = task.executionEnvironmentSnapshotJSON
        // The person moved the task to the Mac after the queue admitted it.
        task.executionEnvironmentSnapshotJSON = ExecutionEnvironmentStore.encodeSnapshot(.host)
        let (run, failure) = await settle(box, task, copy: copy)
        #expect(failure == nil)
        #expect(DockerExecutionPlanner.resolveEnvironment(for: task).isHost)
        for json in [copy.executionEnvironmentSnapshotJSON, run.executionEnvironmentSnapshotJSON] {
            #expect(ExecutionEnvironmentStore.decode(json).containerWorkingDirectory == "/app")
        }
    }

    @Test("An image that cannot be used fails that launch once, with its reason")
    func launchReportsTheImage() async throws {
        let project = try ContainerProjectFixture("F2-one-stage"); defer { project.remove() }
        let box = try ContainerBoxHarness(project.path); defer { box.cleanup() }
        let task = try await dockerfileTask(box)
        let (run, failure) = await settle(box, task, path: .noShell)
        #expect(failure?.didPass == false)
        #expect(run.status == .failed && run.stopReason == "docker_image_without_shell")
    }

    @Test("Stopping the task stops the build and leaves the ending to the launch")
    func launchIsCancelled() async throws {
        let project = try ContainerProjectFixture("F2-one-stage"); defer { project.remove() }
        let box = try ContainerBoxHarness(project.path); defer { box.cleanup() }
        let task = try await dockerfileTask(box)
        box.docker.workTime = .seconds(60)
        let docker = box.docker
        let builds = docker.count("build")
        let (run, failure) = await settle(box, task, isCancelled: { docker.count("build") > builds })
        #expect(failure == nil && run.status == .running)
        #expect(DockerExecutionPlanner.resolveEnvironment(for: task).awaitsImagePath)
    }
}
