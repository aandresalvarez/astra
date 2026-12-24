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

    @Test("Rebuild builds the image Docker already has, and the project learns the new one")
    func rebuild() async throws {
        let project = try ContainerProjectFixture("F2-one-stage"); defer { project.remove() }
        let box = try ContainerBoxHarness(project.path); defer { box.cleanup() }
        var verb: WorkspaceContainerPresentation.Detail.Verb? { box.row?.details.first { $0.key == "Image" }?.verb }
        await box.open()
        #expect(verb == nil)
        try box.choose("Container")
        try await box.until("ready") { box.line?.hasSuffix("Ready") == true && box.saved.imageDigest != nil }
        let first = box.saved
        #expect(verb == .rebuildImage)
        box.model.perform(.rebuildImage)
        try await box.until("the new image") { box.saved.imageDigest != first.imageDigest }
        #expect(box.docker.count("build") == 2 && box.saved.id == first.id && box.saved.image == first.image)
        #expect(box.line?.hasSuffix("Ready") == true)
        // Asked once, built once.
        await box.open()
        try await box.until("the look") { box.line?.hasSuffix("Ready") == true }
        #expect(box.docker.count("build") == 2)
    }

    @Test("A name given to another image is checked again before it is ready")
    func retaggedImage() async throws {
        let project = try ContainerProjectFixture("F2-one-stage"); defer { project.remove() }
        let box = try ContainerBoxHarness(project.path); defer { box.cleanup() }
        await box.open()
        try box.choose("Container")
        try await box.until("ready") { box.line?.hasSuffix("Ready") == true && box.saved.imageDigest != nil }
        let name = try #require(box.saved.image)
        box.docker.images[name] = .init(id: "sha256:another")
        await box.model.refresh()
        try await box.until("the other image") { box.saved.imageDigest == "sha256:another" }
        #expect(box.docker.count("build") == 1)
    }

    @Test("A draft and new work follow changed files, the draft's history says so, and a task that ran stays")
    func followsTheFiles() async throws {
        let project = try ContainerProjectFixture("F2-one-stage"); defer { project.remove() }
        let box = try ContainerBoxHarness(project.path); defer { box.cleanup() }
        await box.open()
        try box.choose("Container")
        let (draft, done) = (box.task(), box.task(.completed))
        let old = box.saved
        try project.write("FROM alpine:3.20\nWORKDIR /other\n", to: "Dockerfile")
        await box.open(done)
        #expect(DockerExecutionPlanner.resolveEnvironment(for: done).definitionID == old.definitionID)
        #expect(done.events.isEmpty)
        await box.open(draft)
        let new = box.saved
        #expect(new.definitionID != old.definitionID && new.definitionSource == old.definitionSource)
        #expect(DockerExecutionPlanner.resolveEnvironment(for: draft).definitionID == new.definitionID)
        func said() -> [String] {
            draft.events.filter { $0.type == WorkspaceContainerPreparationEvent.eventType.rawValue }
                .compactMap { WorkspaceContainerPreparationEvent.visibleText(payload: $0.payload) }
        }
        #expect(said() == ["The project's container files changed. This task now uses the container they define."])
        // Saved, not only set.
        #expect(!box.store.context.hasChanges)
        await box.open(draft)
        #expect(said().count == 1)
    }

    @Test("Of two looks at the files at once, only the newer one counts")
    func overlappingRefreshes() async throws {
        let project = try ContainerProjectFixture("F2-one-stage"); defer { project.remove() }
        let slow = SlowThenFast()
        try project.write("services:\n  app:\n    image: alpine:3.20\n", to: "compose.yaml")
        let box = try ContainerBoxHarness(project.path, compose: slow); defer { box.cleanup() }
        box.model.show(box.workspace)
        let older = Task { await box.model.refresh() }
        try await box.until("the first look") { slow.count == 1 }
        let newer = Task { await box.model.refresh() }
        try await box.until("the second look") { slow.count == 2 }
        await newer.value
        let shown = String(describing: box.row)
        #expect(shown.contains("Install Docker Compose"))
        slow.release()
        await older.value
        #expect(String(describing: box.row) == shown && !box.model.isRefreshing)
    }

    /// Holds the first question until it is released.
    private final class SlowThenFast: ComposeProjectReading, @unchecked Sendable {
        private let lock = NSLock()
        private var _count = 0
        private var isReleased = false
        var count: Int { lock.withLock { _count } }
        func release() { lock.withLock { isReleased = true } }
        func project(files: [String], folder: String) async -> Result<ComposeProject, ComposeReadFailure> {
            let mine = lock.withLock { _count += 1; return _count }
            while mine == 1, !lock.withLock({ isReleased }) { try? await Task.sleep(for: .milliseconds(5)) }
            return .failure(mine == 1 ? .invalid("an older answer") : .pluginMissing)
        }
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

    @Test("A launch after a rebuild learns the new image's folder, and one with the same image asks nothing")
    func launchAfterARebuild() async throws {
        let project = try ContainerProjectFixture("F2-one-stage"); defer { project.remove() }
        let box = try ContainerBoxHarness(project.path); defer { box.cleanup() }
        let task = try await dockerfileTask(box)
        _ = await settle(box, task)
        let known = DockerExecutionPlanner.resolveEnvironment(for: task)
        #expect(known.containerWorkingDirectory == "/app")
        _ = await settle(box, task, path: .folder("/never"))
        #expect(DockerExecutionPlanner.resolveEnvironment(for: task) == known)
        box.docker.images[try #require(known.image)] = .init(id: "sha256:another")
        // Docker that does not answer says nothing about the image.
        box.docker.isDown = true
        #expect(await settle(box, task, path: .folder("/new")).failure == nil)
        #expect(DockerExecutionPlanner.resolveEnvironment(for: task) == known)
        box.docker.isDown = false
        let (run, failure) = await settle(box, task, path: .folder("/new"))
        #expect(failure == nil)
        for json in [task.executionEnvironmentSnapshotJSON, run.executionEnvironmentSnapshotJSON] {
            #expect(ExecutionEnvironmentStore.decode(json).containerWorkingDirectory == "/new")
            #expect(ExecutionEnvironmentStore.decode(json).imageDigest == "sha256:another")
        }
    }

    @Test("After a Stop the launch checks end there: no failure, no question")
    func stopEndsTheChecks() async throws {
        let project = try ContainerProjectFixture("F7-dev-container-image"); defer { project.remove() }
        let box = try ContainerBoxHarness(project.path); defer { box.cleanup() }
        let task = box.task(.running)
        task.executionEnvironmentSnapshotJSON = ExecutionEnvironmentStore.encodeSnapshot(.init(
            id: "image:test", kind: .dockerImage, displayName: "Test", image: "alpine:3.20"
        ))
        let run = TaskRun(task: task)
        box.store.context.insert(run)
        let result = await AgentRuntimeLaunchPreflight.preflightDockerImageBeforeLaunchResult(
            task: task, run: run, modelContext: box.store.context, phase: .run,
            localDockerEndpoint: { Issue.record("Docker was asked"); return nil }, isCancelled: { true }
        )
        #expect(!result.didPass && run.status == .running && task.status == .running && task.events.isEmpty)
        AgentRuntimeLaunchPreflight.settleStop(task: task, run: run, modelContext: box.store.context)
        #expect(task.status == .cancelled && run.status != .running)
    }
}
