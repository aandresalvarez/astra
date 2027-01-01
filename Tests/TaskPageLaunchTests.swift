import Foundation
import Testing
import ASTRACore
import ASTRAModels
@testable import ASTRA

/// The launch says which page a run has, and that the run is over, however it
/// ends.
@Suite("Runs and their page", .serialized)
@MainActor
struct TaskPageLaunchTests {
    enum End: String, CaseIterable { case finished, failed, missing, cancelled }

    @Test("Every run that begins ends, and leaves no key to the page", arguments: End.allCases)
    func ends(_ end: End) async throws {
        let f = try TaskPageFixture()
        defer { f.close() }
        let page = f.page()
        #expect(f.pages.give(page, to: f.a))
        let environment = try await f.tasks.waitForEnvironment(f.tasks.a)
        let events = Events()
        f.registry.observeRuns { events.add($0) }
        let runner = AgentRuntimeProcessRunner(
            sandboxSettingsProvider: { _ in .init(enforcement: .off) }, hostControlBrokerSessionManager: NoBroker()
        )
        runner.browserBridgeRegistry = f.registry
        let folder = FileManager.default.temporaryDirectory.path, runID = UUID()
        let script = switch end {
        case .finished, .missing: "echo done"
        case .failed: "echo failed; exit 3"
        case .cancelled: "echo ready; exec /bin/sleep 600"
        }
        let plan = AgentRuntimeProcessLaunchPlan(
            runtime: .openCodeCLI, executablePath: end == .missing ? "/nonexistent/provider" : "/bin/sh",
            arguments: ["-c", script], currentDirectory: folder, environment: environment,
            browserShimDirectory: nil, providerVersion: nil, parsesJSONLines: false
        )

        let result = await runner.runRuntimeProcess(
            adapter: PageRunAdapter(plan: plan), prompt: "Synthetic", task: f.tasks.a, workspacePath: folder,
            executablePath: plan.executablePath, homeDirectory: folder, permissionPolicy: .restricted, timeoutSeconds: 120,
            runID: runID, onLine: { _, _ in if end == .cancelled { runner.cancel() } }
        )

        #expect((result.exitCode == 0) == (end == .finished))
        let runs = events.all
        #expect(runs.contains(where: { if case .stopped = $0 { true } else { false } }) == (end == .cancelled))
        guard case .began(let run) = runs.first, case .ended(let ended) = runs.last else {
            Issue.record("The launch did not tell its beginning and its end")
            return
        }
        #expect(run == ended && run.owner == f.a && run.runID == runID && run.sessionID == page.bridgeSessionID)
        #expect(f.registry.currentRun(of: f.a) == nil)
        #expect(f.tasks.environment(f.tasks.a)["ASTRA_BROWSER_TOKEN"] != run.token)
        #expect(f.pages.owner(of: page) == f.a && f.pages.canGive(page, to: f.b) && f.pages.waits.isEmpty)
    }

    /// From the line that the agent writes to what the page lets through, with
    /// the rules of the run in between.
    @Test("The page of a run at Ask lets a change through when the person allows it, and not before", arguments: [true, false])
    func asks(isAllowed: Bool) async throws {
        let f = try TaskPageFixture()
        defer { f.close() }
        #expect(f.pages.give(f.page(), to: f.a))
        let environment = try await f.tasks.waitForEnvironment(f.tasks.a)
        let runner = AgentRuntimeProcessRunner(
            sandboxSettingsProvider: { _ in .init(enforcement: .off) }, hostControlBrokerSessionManager: NoBroker()
        )
        runner.browserBridgeRegistry = f.registry
        let folder = FileManager.default.temporaryDirectory.path
        let question = #"{"type":"control_request","request_id":"r","request":{"subtype":"can_use_tool","tool_name":"mcp__astra_browser__browser","input":{"command":"click","arguments":["--label","Save"]}}}"#
        let plan = AgentRuntimeProcessLaunchPlan(
            runtime: .claudeCode, executablePath: "/bin/sh",
            arguments: ["-c", "read first; printf '%s\\n' '\(question)'; read answer; echo answered"], currentDirectory: folder,
            environment: environment, browserShimDirectory: nil, providerVersion: nil, parsesJSONLines: false,
            interactiveAsk: .init(initialStdinMessage: "go")
        )
        let seen = Seen()
        let registry = f.registry, owner = f.a
        let earlier = ShellCommandRiskClassifier.browserApprovalGrants(command: "astra-browser fill --label Note --text a")
        _ = await runner.runRuntimeProcess(
            adapter: PageRunAdapter(plan: plan), prompt: "Synthetic", task: f.tasks.a, workspacePath: folder,
            executablePath: plan.executablePath, homeDirectory: folder, permissionPolicy: .restricted,
            permissionManifest: TaskPageChangesTests.manifest(level: .review, grants: earlier), timeoutSeconds: 120, runID: UUID(),
            onInteractiveAsk: { _ in
                seen.add(registry.currentRun(of: owner)?.pageChanges)
                return isAllowed ? .allow : .deny(message: "no")
            },
            onLine: { line, _ in if line.contains("answered") { seen.add(registry.currentRun(of: owner)?.pageChanges) } }
        )
        let fill = try #require(BrowserChangeKey.key(of: ["fill", "--label", "Note", "--text", "a"]))
        let click = try #require(BrowserChangeKey.key(of: ["click", "--label", "Save"]))
        #expect(seen.all == [.approved([fill]), .approved(isAllowed ? [fill, click] : [fill])])
    }
}

private final class Events: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [ShelfBrowserRunEvent] = []
    var all: [ShelfBrowserRunEvent] { lock.withLock { events } }
    func add(_ event: ShelfBrowserRunEvent) { lock.withLock { events.append(event) } }
}

private final class Seen: @unchecked Sendable {
    private let lock = NSLock()
    private var changes: [TaskPageChanges?] = []
    var all: [TaskPageChanges?] { lock.withLock { changes } }
    func add(_ change: TaskPageChanges?) { lock.withLock { changes.append(change) } }
}

private final class NoBroker: HostControlBrokerSessionManaging {
    func isAvailable() -> Bool { true }
    func prepare(
        task _: AgentTask, runID _: UUID?, runtime _: AgentRuntimeID?, capabilityScope _: TaskCapabilityPromptScope,
        requiredTools _: [String], currentDirectory _: String, sshRoute _: RemoteWorkspaceSSHRoute?
    ) -> Bool { true }
    func registerProviderProcess(taskID _: UUID, runID _: UUID?, processID _: Int32) {}
    func refuseNewRequests(taskID _: UUID, runID _: UUID?) {}
    func stop(taskID _: UUID, runID _: UUID?) {}
}

private struct PageRunAdapter: AgentRuntimeProcessLaunchPlanning, AgentRuntimeProcessEventParsing {
    let plan: AgentRuntimeProcessLaunchPlan
    var id: AgentRuntimeID { plan.runtime }
    var descriptor: AgentRuntimeDescriptor { AgentRuntimeAdapterRegistry.descriptor(for: id) }
    let providerRuntimeMessages = ProviderRuntimeMessages.claudeCode
    func makeProcessLaunchPlan(context: AgentRuntimeProcessLaunchContext) -> AgentRuntimeProcessLaunchPlan { plan }
    func parseProcessEvents(line: String, parsesJSONLines: Bool) -> [ParsedEvent] { [.text(text: line)] }
    func blockingProcessPermissionMessage(line: String, parsesJSONLines: Bool) -> String? { nil }
}
