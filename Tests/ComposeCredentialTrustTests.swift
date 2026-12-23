import Foundation
import SwiftData
import Testing
import ASTRACore
import ASTRAModels
import ASTRAPersistence
@testable import ASTRA

/// A Compose project's own container is made where every other one is, so the
/// person's answer about a credential decides for it too. The services beside
/// it are made by code of their own, which has no credential to give.
@Suite("Compose credential trust", .serialized)
@MainActor
struct ComposeCredentialTrustTests {
    private let credential = ExecutionEnvironmentCredentialProjection.gcpADCID
    private let refused = ContainerCredentialTrustEvent.refusedStopReason

    @Test("Not now keeps the credential out of a Compose project's container, and asks nothing more")
    func notNow() async throws {
        let l = try Launch(); defer { l.cleanup() }
        let home = l.h.rootURL.appendingPathComponent("home").path
        let gcloud = ExecutionEnvironmentCredentialProjection.defaultGCPADCHostPath(homeDirectory: home)
        try FileManager.default.createDirectory(atPath: gcloud, withIntermediateDirectories: true)
        try "{}".write(
            toFile: (gcloud as NSString).appendingPathComponent(ExecutionEnvironmentCredentialProjection.gcpADCFileName),
            atomically: true, encoding: .utf8
        )
        var saved = l.environment(credential: false)
        saved.setCredentialProjections([.gcpADC(hostPath: gcloud)])
        l.task.executionEnvironmentSnapshotJSON = ExecutionEnvironmentStore.encodeSnapshot(saved)
        func preflight() -> AgentRuntimeLaunchPreflightResult {
            let run = TaskRun(task: l.task)
            l.h.context.insert(run)
            return AgentRuntimeLaunchPreflight.preflightCredentialProjectionBeforeLaunchResult(
                task: l.task, run: run, modelContext: l.h.context, phase: "test", codeDirectory: l.folder,
                launchTask: nil, inputPaths: [], homeDirectoryPath: home
            )
        }
        #expect(preflight().reason == ContainerCredentialTrustEvent.stopReason)
        #expect(ContainerCredentialTrustService.answer(.notNow, task: l.task, modelContext: l.h.context))
        #expect(preflight().didPass)

        // The services stay, and nothing made for the task names the credential.
        var environment = DockerExecutionPlanner.resolveEnvironment(for: l.task)
        #expect(environment.declines(credential, for: l.task.id) && environment.companionServices == saved.companionServices)
        environment.mounts = DockerExecutionPlanner.mountPlan(
            currentDirectory: l.folder, environment: environment, task: l.task, homeDirectoryPath: home
        )
        #expect(await l.prepare(environment) == nil)
        #expect(l.docker.count("create") == 2)
        #expect(!l.docker.calls.joined().contains { $0.contains("gcloud") || $0.contains("GOOGLE_") })
    }

    @Test("Without a yes nothing of a Compose project is made; with it only the project's own container holds the credential")
    func connect() async throws {
        let l = try Launch(); defer { l.cleanup() }
        let environment = l.environment()
        #expect(await l.prepare(environment)?.runtimeStopReason == refused)
        #expect(l.docker.containers.isEmpty && l.docker.networks.isEmpty)
        #expect(l.docker.count("create") == 0 && l.docker.count("network", "create") == 0)

        try l.h.context.trustingContainerCredential(for: environment, in: l.folder)
        #expect(await l.prepare(environment) == nil)
        let made = l.docker.calls.filter { $0.first == "create" }
        #expect(made.count == 2)
        let holding = made.filter { $0.contains { $0.contains("gcloud") } }
        #expect(holding.count == 1 && holding.first?.contains(l.name) == true)
    }

    @Test("A yes taken back while the services come up starts no container with the credential, new or kept")
    func takenBackWhileServicesStart() async throws {
        let l = try Launch(); defer { l.cleanup() }
        let environment = l.environment()
        let answers = ContainerCredentialTrustStore(for: l.h.context)
        let project = ContainerCredentialProject.identity(ofFolder: l.folder).project
        let service = "\(l.name).db"
        let takesBack: @Sendable (String) -> RunResult = { name in
            if name == service {
                _ = try? answers.remove(project: project, credentialID: ExecutionEnvironmentCredentialProjection.gcpADCID)
            }
            return StatefulFakeDocker.ok()
        }

        // A first container: the service is up, and is taken back with its network.
        try l.h.context.trustingContainerCredential(for: environment, in: l.folder)
        l.docker.onStart = takesBack
        #expect(await l.prepare(environment)?.runtimeStopReason == refused)
        #expect(l.docker.containers.isEmpty && l.docker.networks.isEmpty)

        // One kept from the last message, which would only be started again.
        l.docker.onStart = { _ in StatefulFakeDocker.ok() }
        try l.h.context.trustingContainerCredential(for: environment, in: l.folder)
        #expect(await l.prepare(environment) == nil)
        for name in [l.name, service] { l.docker.containers[name]?.isRunning = false }
        l.docker.networks = [:]
        l.docker.forgetCalls()
        l.docker.onStart = takesBack
        #expect(await l.prepare(environment)?.runtimeStopReason == refused)
        #expect(l.docker.calls.contains(["start", service]))
        #expect(!l.docker.calls.contains(["start", l.name]))
        #expect(l.docker.containers.values.allSatisfy { !$0.isRunning })
    }

    @Test("A Compose project whose container could write the answers is not started, nor are its services")
    func answersFolder() async throws {
        let l = try Launch(); defer { l.cleanup() }
        var environment = l.environment(credential: false)
        environment.mounts.append(.init(
            hostPath: l.h.rootURL.path, containerPath: "/data", access: .readWrite, role: .additionalPath
        ))
        let result = await l.prepare(environment)
        #expect(result?.runtimeStopReason == refused)
        #expect(result?.runtimeStopMessage?.contains("your answers about credentials") == true)
        #expect(l.docker.count("create") == 0 && l.docker.networks.isEmpty)
    }

    @Test("Beside the credential a Compose project's setup does not run, and both the person and the agent hear why")
    func setupIsLeftOut() async throws {
        let l = try Launch(); defer { l.cleanup() }
        var environment = l.environment()
        environment.setupCommands = [.init(phase: .create, group: "setup", arguments: ["/bin/sh", "-c", "make install"])]
        try l.h.context.trustingContainerCredential(for: environment, in: l.folder)
        #expect(await l.prepare(environment) == nil)
        #expect(l.docker.commands().isEmpty)
        let said = l.owner.savedPayloads(WorkspaceContainerPreparationEvent.eventType)
            .compactMap(WorkspaceContainerPreparationEvent.visibleText)
        #expect(said.contains { $0.contains("does not run a Compose project's setup") && $0.contains("make install") })
        // Moving the task to another container would change nothing here.
        #expect(!said.contains { $0.contains("move the task") })
        let guidance = AgentRuntimeRunEnvironmentContext(taskSnapshot: environment, runSnapshot: environment)
            .appendingContainerGuidance(to: "Run")
        #expect(guidance.contains("does not run a Compose project's commands") && guidance.contains("`make install`"))
    }

    /// A task of a Compose project, with a Docker that remembers.
    @MainActor
    private final class Launch {
        let h: HeadlessChatHarness
        let task: AgentTask
        let owner: RuntimeExecutionOwner
        let docker = StatefulFakeDocker()
        let runner: AgentRuntimeProcessRunner
        let folder: String

        init() throws {
            h = try HeadlessChatHarness(persistentStore: true)
            task = h.makeTask(runtime: .claudeCode, goal: "Run", model: "test")
            try h.context.save()
            owner = try #require(RuntimeExecutionOwner.acquire(task: task, context: h.context, maxRunSeconds: 60))
            docker.images = ["project:1": .init(id: "sha256:one"), "postgres:16": .init(id: "sha256:pg")]
            let runtime = docker.runtime
            runner = AgentRuntimeProcessRunner(dockerRuntimeProvider: { runtime })
            runner.workspaceContainerService = WorkspaceContainerService(runner: docker)
            runner.configureExecutionOwner(owner)
            folder = TaskWorkspaceAccess(task: task).codeWorkingDirectory
        }

        func cleanup() { owner.finish(); h.cleanup() }

        var name: String {
            DockerWorkspaceMCPProjection.containerName(for: environment(), taskID: task.id) ?? ""
        }

        func environment(credential: Bool = true) -> WorkspaceExecutionEnvironment {
            var environment = WorkspaceExecutionEnvironment(
                id: "compose:test", kind: .dockerCompose, displayName: "Test Compose", sourcePath: folder, image: "project:1",
                composeService: "app",
                mounts: [.init(hostPath: folder, containerPath: "/workspace", access: .readWrite, role: .workspace)],
                companionServices: [.init(name: "db", image: "postgres:16")]
            )
            if credential {
                environment.setCredentialProjections([.gcpADC()])
                environment.mounts += environment.effectiveCredentialProjections.map(\.mount)
            }
            return environment
        }

        func prepare(_ environment: WorkspaceExecutionEnvironment) async -> AgentProcessResult? {
            await runner.prepareWorkspaceContainer(
                for: AgentRuntimeProcessLaunchPlan(
                    runtime: .claudeCode, executablePath: "/usr/bin/false", arguments: [], currentDirectory: folder, environment: [:],
                    browserShimDirectory: nil, providerVersion: nil, parsesJSONLines: false, executionEnvironment: environment
                ),
                context: AgentRuntimeProcessLaunchContext(
                    prompt: "Run", task: task, workspacePath: folder, executablePath: "/usr/bin/false",
                    providerHomeDirectory: "", permissionPolicy: .restricted, executionPolicy: .default, permissionManifest: nil, timeoutSeconds: 5
                )
            )
        }
    }
}
