import Foundation
import SwiftData
import Testing
import ASTRACore
import ASTRAModels
import ASTRAPersistence
@testable import ASTRA
@testable import HostControlToolSupport

/// After Stop the provider has a few seconds to close. In that time ASTRA
/// refuses what the stopped run asks for, and nobody else's requests. The
/// connector writes and the GitHub reviews are in their own suites.
@Suite("Requests of a stopped run", .serialized)
@MainActor
struct StoppedRunRequestsTests {
    // MARK: - The project's container

    /// Two launches as the app makes them, each with the relay the launch
    /// itself opened for it.
    @Test("Stop closes the stopped run's way into its container and to the host tools, and not another run's")
    func stopRefusesTheStoppedRunOnly() async throws {
        let stopped = try Launch(); defer { stopped.remove() }
        let other = try Launch(); defer { other.remove() }
        let first = stopped.start(), second = other.start()
        try #require(await stopped.isReady())
        try #require(await other.isReady())
        let relay = try #require(stopped.runner.requestChannels?.relay)
        let otherRelay = try #require(other.runner.requestChannels?.relay)
        #expect(relay != otherRelay)
        #expect(relay.takesNewCommands && otherRelay.takesNewCommands)
        #expect(stopped.broker.refused.isEmpty)

        stopped.runner.cancel()

        // The provider is still there: it does not close on the first signal.
        #expect(!relay.takesNewCommands)
        #expect(stopped.broker.refused == [BrokerSpy.Refusal(taskID: stopped.task.id, runID: stopped.runID)])
        #expect(otherRelay.takesNewCommands)
        #expect(other.broker.refused.isEmpty)
        stopped.release(); other.release()
        _ = await first.value
        #expect(await second.value.exitCode == 0)
        #expect(other.broker.refused.isEmpty)
    }

    // MARK: - The task's browser

    @Test("Stop closes the task's browser to the stopped run, and not to the follow-up or to another task")
    func stopRefusesTheBrowser() async throws {
        let stopped = try Launch(), other = try Launch()
        defer { stopped.remove(); other.remove() }
        // Their own registry: other suites reset the app's shared one.
        let browsers = ShelfBrowserBridgeRegistry()
        stopped.runner.browserBridgeRegistry = browsers
        other.runner.browserBridgeRegistry = browsers
        let browser = ShelfBrowserSession.pageForTesting(registry: browsers)
        let otherBrowser = ShelfBrowserSession.pageForTesting(registry: browsers)
        defer { browser.teardown(); otherBrowser.teardown() }
        var served = 0
        browser.bridgeCommandHandlerForTesting = { _ in served += 1; return .json(["ok": true]) }
        otherBrowser.bridgeCommandHandlerForTesting = { _ in .json(["ok": true]) }
        browser.bindToTask(stopped.task.id, ownerID: stopped.task.persistentModelID)
        otherBrowser.bindToTask(other.task.id, ownerID: other.task.persistentModelID)
        let held = try await Self.browserEnvironment(stopped.task, in: browsers)
        let otherHeld = try await Self.browserEnvironment(other.task, in: browsers)
        let first = stopped.start(), second = other.start()
        try #require(await stopped.isReady())
        try #require(await other.isReady())
        #expect(try await Self.ask(held).status == 200)

        stopped.runner.cancel()

        let refused = try await Self.ask(held)
        #expect(refused.status == 409)
        #expect(refused.body.contains("This run was stopped, so ASTRA did nothing for this request."))
        #expect(served == 1)
        #expect(try await Self.ask(otherHeld).status == 200)
        // The follow-up is given its own token at the same address.
        let next = try await Self.browserEnvironment(stopped.task, in: browsers)
        #expect(next["ASTRA_BROWSER_URL"] == held["ASTRA_BROWSER_URL"])
        #expect(try await Self.ask(next).status == 200)
        stopped.release(); other.release()
        _ = await first.value
        _ = await second.value

        // The runner has no run now, so Stop on it closes nobody's browser.
        #expect(stopped.runner.requestChannels == nil)
        stopped.runner.cancel()
        #expect(try await Self.ask(next).status == 200)
    }

    private static func browserEnvironment(_ task: AgentTask, in browsers: ShelfBrowserBridgeRegistry) async throws -> [String: String] {
        for _ in 0..<500 {
            let found = browsers.environmentVariables(for: task.id, ownerID: ShelfBrowserOwner(task).modelID)
            if found["ASTRA_BROWSER_URL"] != nil { return found }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw BrowserOwnerTestFailure.timeout
    }

    private static func ask(_ environment: [String: String]) async throws -> (status: Int, body: String) {
        let address = try #require(environment["ASTRA_BROWSER_URL"]), token = try #require(environment["ASTRA_BROWSER_TOKEN"])
        var request = URLRequest(url: try #require(URL(string: address + "/health")))
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await URLSession.shared.data(for: request)
        return ((response as? HTTPURLResponse)?.statusCode ?? 0, String(decoding: data, as: UTF8.self))
    }

    @MainActor
    private final class Launch {
        let harness: HeadlessChatHarness
        let task: AgentTask
        let runner: AgentRuntimeProcessRunner
        let broker = BrokerSpy()
        let runID = UUID()
        private var hold: URL { harness.rootURL.appendingPathComponent("hold") }
        private var ready: URL { harness.rootURL.appendingPathComponent("ready") }

        init() throws {
            harness = try HeadlessChatHarness()
            task = harness.makeTask(runtime: .openCodeCLI, goal: "Run the tests", model: "test")
            task.executionEnvironmentSnapshotJSON = ExecutionEnvironmentStore.encode(WorkspaceExecutionEnvironment(
                id: "image:test", kind: .dockerImage, displayName: "Test", image: "astra/test:latest"
            ))
            let docker = StatefulFakeDocker()
            docker.images = ["astra/test:latest": .init(id: "sha256:test")]
            let resolution = docker.runtime
            runner = AgentRuntimeProcessRunner(
                sandboxSettingsProvider: { _ in .init(enforcement: .off) }, dockerRuntimeProvider: { resolution },
                hostControlBrokerSessionManager: broker
            )
            runner.workspaceContainerService = WorkspaceContainerService(runner: docker)
            try Data().write(to: hold)
        }

        func start() -> Task<AgentProcessResult, Never> {
            let folder = harness.workspaceURL.path
            let plan = AgentRuntimeProcessLaunchPlan(
                runtime: .openCodeCLI, executablePath: "/bin/sh",
                arguments: ["-c", "trap '' TERM; : > \"$1\"; while [ -e \"$0\" ]; do /bin/sleep 0.05; done", hold.path, ready.path],
                currentDirectory: folder, environment: [:], browserShimDirectory: nil, providerVersion: nil, parsesJSONLines: false
            )
            return Task { @MainActor in
                await runner.runRuntimeProcess(
                    adapter: StoppedRunFixtureAdapter(plan: plan), prompt: "Synthetic", task: task, workspacePath: folder,
                    executablePath: "/bin/sh", homeDirectory: folder, permissionPolicy: .restricted, timeoutSeconds: 120,
                    runID: runID, onLine: { _, _ in }
                )
            }
        }

        func isReady() async -> Bool {
            for _ in 0..<3_000 {
                if FileManager.default.fileExists(atPath: ready.path) { return true }
                try? await Task.sleep(nanoseconds: 10_000_000)
            }
            return false
        }

        func release() { try? FileManager.default.removeItem(at: hold) }
        func remove() { release(); harness.cleanup() }
    }

    @Test("A run that ends on its own is never refused")
    func normalEndRefusesNothing() async throws {
        let broker = BrokerSpy()
        let runner = AgentRuntimeProcessRunner(
            sandboxSettingsProvider: { _ in .init(enforcement: .off) }, hostControlBrokerSessionManager: broker
        )
        let folder = FileManager.default.temporaryDirectory.path
        let plan = AgentRuntimeProcessLaunchPlan(
            runtime: .openCodeCLI, executablePath: "/bin/echo", arguments: ["done"], currentDirectory: folder,
            environment: [:], browserShimDirectory: nil, providerVersion: nil, parsesJSONLines: false
        )
        let result = await runner.runRuntimeProcess(
            adapter: StoppedRunFixtureAdapter(plan: plan), prompt: "Synthetic", task: AgentTask(title: "Ends", goal: "Synthetic"),
            workspacePath: folder, executablePath: "/bin/echo", homeDirectory: folder, permissionPolicy: .restricted,
            timeoutSeconds: 60, runID: UUID(), onLine: { _, _ in }
        )
        #expect(result.exitCode == 0)
        #expect(broker.refused.isEmpty)
    }

    @Test("A refused command is answered with why, and the container's stop still waits for one that is running")
    func refusalIsAnsweredAndTheStopStillWaits() async throws {
        let fixture = try WorkspaceToolCLITests.Fixture(); defer { fixture.remove() }
        let helper = try BuiltProductLocator.requiredExecutablePath(named: "astra-workspace")
        let relay = try #require(WorkspaceCommandRelayBroker(configuration: fixture.configuration, helperPath: helper, provider: getpid()))
        defer { relay.stop() }
        relay.refuseNewCommands()
        let late = await ProcessBinaryRunner().run(
            path: helper, args: ["exec", "--timeout", "5", "--", "make late"], timeout: 60, environment: relay.environment(addedTo: [:])
        )
        #expect(late.exitCode == 1)
        #expect(late.stderr.contains("was stopped") && late.stderr.contains("the command was not run"))
        #expect(!fixture.log.contains("make late"))

        let name = "astra-gate-\(UUID().uuidString)"
        let gate = WorkspaceCommandRelayGate(container: name)
        WorkspaceCommandRelayGate.register(gate)
        let found: Int? = gate.admitting {
            gate.refuse()
            return WorkspaceCommandRelayGate.closing(container: name).count
        }
        #expect(found == 1)
        #expect(gate.admitting { 1 } == nil)
    }

    // MARK: - Host tools

    @Test("The broker answers no request of a stopped run, and still answers another run of the same task")
    func brokerRefusesTheStoppedRunOnly() async throws {
        let container = try ModelContainer(
            for: ASTRASchema.current, migrationPlan: ASTRAMigrationPlan.self,
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
        )
        let context = container.mainContext
        let task = AgentTask(title: "History", goal: "Synthetic")
        context.insert(task)
        context.insert(TaskEvent(task: task, eventType: TaskEventTypes.Conversation.userMessage, payload: "synthetic-history-marker"))
        try context.save()
        let scope = TaskCapabilityResolutionSnapshot.capture(
            for: task, providerLaunchContextText: "Synthetic", runtime: .codexCLI, secretStore: NoSecrets()
        ).providerLaunch
        let registry = HostControlBrokerSessionRegistry.shared
        let stoppedRun = UUID(), followUp = UUID()
        defer { for run in [stoppedRun, followUp] { registry.stop(taskID: task.id, runID: run) } }
        for run in [stoppedRun, followUp] {
            // This process stands in for the helper, and its parent for the
            // provider. Codex is the runtime whose requests can come by file.
            try #require(registry.prepare(
                task: task, runID: run, runtime: .codexCLI, capabilityScope: scope, requiredTools: ["history"],
                currentDirectory: "/tmp", expectedHelperPath: Self.processPath(), secretStore: NoSecrets()
            ))
            registry.registerProviderProcess(taskID: task.id, runID: run, processID: getppid())
        }
        func history(_ run: UUID) async throws -> String {
            let drop = try #require(registry.fileDrop(taskID: task.id, runID: run))
            return await Self.exchange(directory: drop.directory, token: drop.token)
        }
        #expect(try await history(stoppedRun).contains("synthetic-history-marker"))

        registry.refuseNewRequests(taskID: task.id, runID: stoppedRun)

        let refused = try await history(stoppedRun)
        #expect(refused.contains("This run was stopped, so ASTRA did nothing for this request."))
        #expect(!refused.contains("synthetic-history-marker"))
        #expect(try await history(followUp).contains("synthetic-history-marker"))
    }

    nonisolated private static func exchange(directory: String, token: String) async -> String {
        let line = #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"history","arguments":{}}}"#
        return await withCheckedContinuation { continuation in
            Thread {
                let reply = try? HostControlBrokerFileDropClient.exchange(line, directory: directory, token: token, timeout: 60)
                continuation.resume(returning: reply ?? "")
            }.start()
        }
    }

    private static func processPath() -> String {
        var buffer = [CChar](repeating: 0, count: 4_096)
        _ = proc_pidpath(getpid(), &buffer, UInt32(buffer.count))
        return String(cString: buffer)
    }
}

private struct NoSecrets: SecretStore {
    func load(key _: String, entityID _: String) -> String? { nil }
    func save(key _: String, value _: String, entityID _: String, label _: String?) -> Bool { false }
    func delete(key _: String, entityID _: String) -> Bool { false }
    func deleteAll(entityID _: String) {}
    func exists(key _: String, entityID _: String) -> Bool { false }
}

private final class BrokerSpy: HostControlBrokerSessionManaging {
    struct Refusal: Equatable { let taskID: UUID; let runID: UUID? }
    private(set) var refused: [Refusal] = []

    func isAvailable() -> Bool { true }
    func prepare(
        task _: AgentTask, runID _: UUID?, runtime _: AgentRuntimeID?, capabilityScope _: TaskCapabilityPromptScope,
        requiredTools _: [String], currentDirectory _: String, sshRoute _: RemoteWorkspaceSSHRoute?
    ) -> Bool { true }
    func registerProviderProcess(taskID _: UUID, runID _: UUID?, processID _: Int32) {}
    func refuseNewRequests(taskID: UUID, runID: UUID?) { refused.append(.init(taskID: taskID, runID: runID)) }
    func stop(taskID _: UUID, runID _: UUID?) {}
}

private struct StoppedRunFixtureAdapter: AgentRuntimeProcessLaunchPlanning, AgentRuntimeProcessEventParsing {
    let plan: AgentRuntimeProcessLaunchPlan
    var id: AgentRuntimeID { plan.runtime }
    var descriptor: AgentRuntimeDescriptor { AgentRuntimeAdapterRegistry.descriptor(for: id) }
    let providerRuntimeMessages = ProviderRuntimeMessages.claudeCode
    func makeProcessLaunchPlan(context: AgentRuntimeProcessLaunchContext) -> AgentRuntimeProcessLaunchPlan { plan }
    func parseProcessEvents(line: String, parsesJSONLines: Bool) -> [ParsedEvent] { [.text(text: line)] }
    func blockingProcessPermissionMessage(line: String, parsesJSONLines: Bool) -> String? { nil }
}
