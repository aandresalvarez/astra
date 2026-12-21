import Foundation
import Testing
import SwiftData
import ASTRACore
import ASTRAModels
import ASTRAPersistence
@testable import ASTRA

/// What ASTRA made in Docker goes when nothing needs it, and nothing else does.
@Suite("Workspace container cleanup")
@MainActor
struct WorkspaceContainerCleanupTests {
    private typealias Label = WorkspaceContainerSpecification.Label

    private func cleanup(_ docker: StatefulFakeDocker) -> WorkspaceContainerCleanup {
        var cleanup = WorkspaceContainerCleanup(runner: docker, app: "test")
        let runtime = docker.runtime
        cleanup.localDocker = { runtime }
        return cleanup
    }

    private func name(_ task: UUID) -> String { DockerWorkspaceMCPProjection.containerName(taskID: task, app: "test") }

    private func container(_ task: UUID, app: String = "test", running: Bool = false) -> StatefulFakeDocker.Container {
        .init(labels: [Label.app: app, Label.task: task.uuidString], image: "sha256:x", isRunning: running)
    }

    @Test("At launch a container goes with its task, one left running is stopped, and a run's is left alone")
    func sweepContainers() async {
        let docker = StatefulFakeDocker()
        let (gone, idle, left, busy, unsure, others) = (UUID(), UUID(), UUID(), UUID(), UUID(), UUID())
        let done = UUID()
        docker.containers = [
            name(gone): container(gone, running: true), name(done): container(done), name(idle): container(idle), name(left): container(left, running: true),
            name(busy): container(busy, running: true), name(unsure): container(unsure, running: true),
            name(others): container(others, app: "prod"),
            // Not ASTRA's, whatever they are called.
            "postgres": .init(labels: [:], image: "sha256:pg", isRunning: true),
            "astra-lookalike": .init(labels: [:], image: "sha256:y"),
            // A person's own container, made from an image that carries the labels.
            "mine": .init(labels: [Label.app: "test", Label.setup: "abc"], image: "sha256:z"),
            WorkspaceContainerService.setupContainerName("abc"): .init(
                labels: [Label.app: "test", Label.setup: "abc"], image: "sha256:x", isRunning: true
            )
        ]
        await cleanup(docker).sweep { id in
            [gone: .missing, done: .finished, idle: .idle, left: .idle, busy: .running][id] ?? .unknown
        }
        let kept = docker.containers
        #expect(Set(kept.keys) == [name(idle), name(left), name(busy), name(unsure), name(others), "postgres", "astra-lookalike", "mine"])
        #expect(kept[name(left)]?.isRunning == false)
        #expect(kept[name(busy)]?.isRunning == true && kept[name(unsure)]?.isRunning == true)
        #expect(kept["postgres"]?.isRunning == true)
    }

    @Test("A setup container a receipt holds is left to its preparation, as is every one when receipts cannot be read")
    func heldSetup() async {
        let docker = StatefulFakeDocker()
        let (held, loose) = (WorkspaceContainerService.setupContainerName("a"), WorkspaceContainerService.setupContainerName("b"))
        docker.containers = [
            held: .init(labels: [Label.app: "test", Label.setup: "a"], image: "sha256:x", isRunning: true),
            loose: .init(labels: [Label.app: "test", Label.setup: "b"], image: "sha256:x", isRunning: true)
        ]
        await cleanup(docker).sweep(use: { _ in .unknown }, preparing: nil)
        #expect(docker.containers.count == 2)
        await cleanup(docker).sweep(use: { _ in .unknown }, preparing: [held])
        #expect(Array(docker.containers.keys) == [held])
    }

    @Test("Volumes and setup images go with their checkout's folder")
    func sweepCheckouts() async throws {
        let docker = StatefulFakeDocker()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("astra-sweep-\(UUID())")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("here"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        func labels(_ folder: String, app: String = "test") -> [String: String] {
            [Label.app: app, Label.checkout: root.appendingPathComponent(folder).path, Label.setup: "k"]
        }
        docker.volumes = [
            "astra-1-packages": labels("here"), "astra-2-packages": labels("gone"), "astra-3-packages": labels("gone", app: "prod"),
            "astra-4-packages": [Label.app: "test", Label.checkout: "/Volumes/not-connected/project"], "mine": [:]
        ]
        docker.images = [
            "astra-setup:a": .init(id: "sha256:a", labels: labels("here")), "astra-setup:b": .init(id: "sha256:b", labels: labels("gone")),
            "astra-setup:c": .init(id: "sha256:c", labels: labels("gone", app: "prod")), "mine:1": .init(id: "sha256:d", labels: labels("gone")),
            "<none>1": .init(id: "sha256:e", labels: labels("here")), "alpine:3.20": .init(id: "sha256:f")
        ]
        await cleanup(docker).sweep { _ in .unknown }
        #expect(Set(docker.volumes.keys) == ["astra-1-packages", "astra-3-packages", "astra-4-packages", "mine"])
        #expect(Set(docker.images.keys) == ["astra-setup:a", "astra-setup:c", "mine:1", "alpine:3.20"])
    }

    @Test("An unnamed setup image is left alone while its setup can still name it")
    func setupBeingNamed() async throws {
        let docker = StatefulFakeDocker()
        docker.images = ["<none>1": .init(id: "sha256:e", labels: [Label.app: "test", Label.setup: "k"])]
        let sweep = cleanup(docker)
        let held = await DockerImageBuildLock.shared.withLock(image: WorkspaceContainerService.setupLock("k")) {
            let running = Task { await sweep.sweep { _ in .unknown } }
            // The sweep has looked once and waits for the setup's turn.
            func looked() -> Bool { docker.calls.contains { $0.contains("sha256:e") && $0.contains("inspect") } }
            for _ in 0..<500 where !looked() { try? await Task.sleep(for: .milliseconds(10)) }
            let didLook = looked()
            docker.images = ["astra-setup:k": .init(id: "sha256:e", labels: [Label.app: "test", Label.setup: "k"])]
            return (didLook, running)
        }
        let (didLook, running) = try #require(held)
        await running.value
        #expect(didLook && !docker.calls.contains(["image", "rm", "sha256:e"]))
        #expect(Array(docker.images.keys) == ["astra-setup:k"])
        await sweep.sweep { _ in .unknown }
        #expect(Array(docker.images.keys) == ["astra-setup:k"])
    }

    @Test("A task marked done keeps a container that is running; a deleted one does not")
    func oneTask() async {
        let docker = StatefulFakeDocker()
        let (stopped, running) = (UUID(), UUID())
        docker.containers = [name(stopped): container(stopped), name(running): container(running, running: true)]
        await cleanup(docker).removing([name(stopped), name(running)], force: false)
        #expect(Array(docker.containers.keys) == [name(running)])
        await cleanup(docker).removing([name(running)], force: true)
        #expect(docker.containers.isEmpty)
    }

    @Test("A deleted task's container stays while another task with the same id is stored")
    func duplicatedTask() throws {
        let h = try HeadlessChatHarness(); defer { h.cleanup() }
        let kept = h.makeTask(runtime: .claudeCode, goal: "Run", model: "test")
        try h.context.save()
        let names = [name(kept.id), name(UUID()), "not-a-task"]
        #expect(WorkspaceContainerCleanup.withoutOwner(names, in: h.context) == Array(names.dropFirst()))
    }

    @Test("Only a task that used a container has one to remove")
    func containerNames() {
        let host = AgentTask(title: "Host", goal: "Host")
        let inside = AgentTask(title: "Inside", goal: "Inside")
        inside.executionEnvironmentSnapshotJSON = ExecutionEnvironmentStore.encode(
            WorkspaceExecutionEnvironment(id: "test", kind: .dockerImage, displayName: "Test", image: "x:1")
        )
        #expect(WorkspaceContainerCleanup.containerNames(of: [host, inside]) == [DockerWorkspaceMCPProjection.containerName(taskID: inside.id)])
    }

    @Test("A run that waits for approval is at work, and a task marked done needs its container no more")
    func taskUse() throws {
        let h = try HeadlessChatHarness(); defer { h.cleanup() }
        let task = h.makeTask(runtime: .claudeCode, goal: "Use", model: "test")
        let run = TaskRun(task: task)
        h.context.insert(run)
        run.status = .running
        task.status = .pendingUser
        try h.context.save()
        #expect(WorkspaceContainerCleanup.use(ofTask: task.id, in: h.context) == .running)
        run.status = .completed
        #expect(WorkspaceContainerCleanup.use(ofTask: task.id, in: h.context) == .idle)
        task.isDone = true
        #expect(WorkspaceContainerCleanup.use(ofTask: task.id, in: h.context) == .finished)
        #expect(WorkspaceContainerCleanup.use(ofTask: UUID(), in: h.context) == .missing)
    }

    @Test("Marking a task done keeps its container when that could not be saved", arguments: [true, false])
    func unsavedDoneState(canSave: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("astra-done-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("source.store")
        let seed = try ModelContainer(for: ASTRASchema.current, configurations: [ModelConfiguration(url: url)])
        let original = AgentTask(title: "Done", goal: "Done")
        original.executionEnvironmentSnapshotJSON = ExecutionEnvironmentStore.encode(
            WorkspaceExecutionEnvironment(id: "test", kind: .dockerImage, displayName: "Test", image: "x:1")
        )
        seed.mainContext.insert(original)
        try seed.mainContext.save()
        let store = try ModelContainer(for: ASTRASchema.current, configurations: [ModelConfiguration(url: url, allowsSave: canSave)])
        store.mainContext.autosaveEnabled = false
        let task = try #require(store.mainContext.fetch(FetchDescriptor<AgentTask>()).first)
        let docker = StatefulFakeDocker()
        let name = DockerWorkspaceMCPProjection.containerName(taskID: task.id)
        docker.containers = [name: container(task.id)]
        let coordinator = TaskLifecycleCoordinator(modelContext: store.mainContext, taskQueue: TaskQueue())
        coordinator.workspaceContainerCleanup = cleanup(docker)
        coordinator.setDoneState(task, to: true)
        for _ in 0..<(canSave ? 500 : 20) where !docker.containers.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        #expect(docker.containers.isEmpty == canSave)
        withExtendedLifetime(seed) {}
    }

    @Test("Docker that does not answer changes nothing")
    func dockerDown() async {
        let docker = StatefulFakeDocker()
        let task = UUID()
        docker.containers = [name(task): container(task)]
        docker.isDown = true
        await cleanup(docker).sweep { _ in .missing }
        #expect(docker.containers.count == 1)
    }

    @Test("A folder on a disk that is not connected is not gone")
    func missingFolders() {
        let temporary = FileManager.default.temporaryDirectory.path
        #expect(!WorkspaceContainerCleanup.isGone(temporary))
        #expect(WorkspaceContainerCleanup.isGone(temporary + "/astra-nothing-\(UUID())/deeper"))
        #expect(!WorkspaceContainerCleanup.isGone("/Volumes/astra-nothing-\(UUID())/project"))
        #expect(!WorkspaceContainerCleanup.isGone("/astra-nothing-\(UUID())/project"))
        #expect(!WorkspaceContainerCleanup.isGone(""))
    }
}
