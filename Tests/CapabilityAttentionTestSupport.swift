import Foundation
import SwiftData
import Testing
import ASTRACore
import ASTRAModels
import ASTRAPersistence
@testable import ASTRA

/// A Mac whose programs answer what the test says. Nothing runs.
final class ScriptedMac: BinaryRunner, @unchecked Sendable {
    private let lock = NSLock()
    private var installed: Set<String> = ["gcloud", "gh"]
    private var signedOut: Set<String> = []
    private var failure: RunResult?
    private var launches = 0
    private var gate: AttentionGate?

    /// Programs started, without the searches for them.
    var launchCount: Int { lock.withLock { launches } }

    func uninstall(_ binary: String) { lock.withLock { _ = installed.remove(binary) } }
    func install(_ binary: String) { lock.withLock { _ = installed.insert(binary) } }
    func signOut(of binary: String) { lock.withLock { _ = signedOut.insert(binary) } }
    func signIn(to binary: String) { lock.withLock { _ = signedOut.remove(binary) } }
    /// Every sign-in check ends like this, until nil.
    func fail(with result: RunResult?) { lock.withLock { failure = result } }
    /// Programs wait at the gate before they answer.
    func hold(at gate: AttentionGate?) { lock.withLock { self.gate = gate } }

    func run(path: String, args: [String], timeout: TimeInterval, environment: [String: String]?) async -> RunResult {
        if args.first == "which" {
            let binary = args.last ?? ""
            return lock.withLock { installed.contains(binary) }
                ? Self.result("/opt/example/\(binary)\n") : Self.result("", code: 1)
        }
        let gate = lock.withLock { () -> AttentionGate? in
            launches += 1
            return self.gate
        }
        await gate?.pass()
        guard args.first == "auth" || args.first == "config" else { return Self.result("1.0.0\n") }
        return lock.withLock {
            if let failure { return failure }
            // An empty answer is how both programs say that nobody signed in.
            return Self.result(signedOut.contains((path as NSString).lastPathComponent) ? "" : "signed in\n")
        }
    }

    static func result(_ stdout: String, code: Int32 = 0, stderr: String = "") -> RunResult {
        RunResult(outcome: .exited(code: code), stdout: stdout, stderr: stderr)
    }
}

/// Holds who comes until it is open.
actor AttentionGate {
    private var isOpen = false
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private(set) var arrivals = 0

    func pass() async {
        arrivals += 1
        guard !isOpen else { return }
        await withCheckedContinuation { waiting.append($0) }
    }

    func open() {
        isOpen = true
        waiting.forEach { $0.resume() }
        waiting = []
    }
}

/// A Keychain that says for each connection whether its keys are there.
final class ScriptedKeys: SecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var outcomes: [String: SecretReadOutcome] = [:]
    private var mainThreadReads = 0

    /// Reads that would have made a window wait.
    var readsOnMainThread: Int { lock.withLock { mainThreadReads } }

    func set(_ outcome: SecretReadOutcome, forKey key: String) { lock.withLock { outcomes[key] = outcome } }

    func read(key: String, entityID: String) -> SecretReadOutcome {
        lock.withLock {
            if Thread.isMainThread { mainThreadReads += 1 }
            return outcomes[key] ?? .value("example")
        }
    }
    func load(key: String, entityID: String) -> String? { nil }
    func save(key: String, value: String, entityID: String, label: String?) -> Bool { false }
    func delete(key: String, entityID: String) -> Bool { false }
    func deleteAll(entityID: String) {}
    func exists(key: String, entityID: String) -> Bool { true }
}

final class ScriptedClock: @unchecked Sendable {
    private let lock = NSLock()
    private var date = Date(timeIntervalSince1970: 1_800_000_000)
    var now: Date { lock.withLock { date } }
    func advance(by seconds: TimeInterval) { lock.withLock { date += seconds } }
}

/// A capability with one connection that needs a key.
enum ExampleTracker {
    static let id = "example-tracker"

    static var package: PluginPackage {
        PluginPackage(
            id: id, name: "Example tracker", icon: "ticket", description: "Tickets", author: "Tests",
            category: "Tests", tags: [], version: "1.0.0", skills: [],
            connectors: [PluginConnector(
                name: "Tracker API", serviceType: "tracker", icon: "network", description: "Tracker",
                baseURL: "https://tracker.example.org", authMethod: "basic",
                credentialHints: [.init(key: "TRACKER_EMAIL", hint: ""), .init(key: "TRACKER_TOKEN", hint: "")],
                configHints: [], notes: ""
            )],
            localTools: [], templates: [], governance: .builtInApproved(riskLevel: .low)
        )
    }

    /// Turns it on, with this connection.
    @MainActor
    static func turnOn(_ connection: Connector, in workspace: Workspace) {
        WorkspaceCapabilityActivation.mutate(workspace) { $0.enableCapability(id) }
        _ = workspace.testBind(connection, toPlugin: id, component: package.connectors[0])
    }
}

/// The model with a Mac, a Keychain, a service and a clock of its own.
@MainActor
final class CapabilityAttentionFixture {
    static let googleCloud = "gcloud-workflow"

    let container: ModelContainer
    var context: ModelContext { container.mainContext }
    let mac = ScriptedMac()
    let keys = ScriptedKeys()
    let clock = ScriptedClock()
    let stops = CapabilityStops(attempts: 2, pause: .milliseconds(1))
    private(set) var model: CapabilityAttentionModel!

    /// What the repair started: commands and pages.
    private(set) var started: [String] = []
    var outcome = RepairActionRunner.Outcome.launched
    var service = CapabilityConnectionCheck.Result.works
    private(set) var saved: [[String: String]] = []
    var savingFails = false
    private(set) var serviceCalls = 0
    /// What another window does while the service is asked, once.
    var meanwhile: (() -> Void)?

    struct NotSaved: Error {}

    init(isOnline: Bool = true, showsRepaired: Duration = .seconds(600)) throws {
        container = try ModelContainer(
            for: ASTRASchema.current, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let (mac, keys, clock) = (mac, keys, clock)
        let checker = EnvironmentHealthChecker(runner: mac, fallbackDirectories: [])
        let cache = PreflightCache(checker: checker, now: { clock.now }, contextualProbe: { _, _, _ in
            .healthy(path: "/opt/example/gh", version: "")
        })
        var actions = CapabilityAttentionActions()
        actions.now = { clock.now }
        actions.isOnline = { isOnline }
        actions.store = { keys }
        actions.library = { .init(packages: [ExampleTracker.package], approvals: []) }
        actions.showsRepaired = showsRepaired
        actions.check = { await Self.passes($0, on: mac) }
        actions.makeCoordinator = { run in
            PluginRepairCoordinator(
                check: { await Self.passes($0, on: mac) }, run: run,
                sleep: { _ in try? await Task.sleep(for: .milliseconds(2)) },
                interval: 1, maxWait: 1_000_000)
        }
        actions.run = { [unowned self] repair in
            started.append(repair.executionCommand ?? repair.url?.absoluteString ?? "")
            return outcome
        }
        actions.saveKeys = { [unowned self] values, id, context in
            if savingFails { throw NotSaved() }
            saved.append(values)
            replaceKey(of: try PluginOperations.account(id, in: context))
        }
        actions.askConnection = { [unowned self] id, context in
            @MainActor func subject() -> String? {
                (try? PluginOperations.account(id, in: context)).map(CapabilityConnectionCheck.subject(of:))
            }
            serviceCalls += 1
            let check = CapabilityConnectionCheck(result: service, date: clock.now)
            let asked = subject()
            let change = meanwhile
            meanwhile = nil
            change?()
            return CapabilityConnectionAnswer(check: check, isCurrent: subject() == asked)
        }
        model = CapabilityAttentionModel(cache: cache, actions: actions, stops: stops)
    }

    private nonisolated static func passes(_ repair: RepairAction, on mac: ScriptedMac) async -> Bool {
        let binary = repair.checkBinary ?? ""
        let result = await mac.run(
            path: "/opt/example/\(binary)", args: repair.checkArguments ?? [], timeout: 1, environment: nil)
        return result.isSuccess && !result.stdout.isEmpty
    }

    func workspace(_ name: String = "Example reports", googleCloud: Bool = true) -> Workspace {
        let workspace = Workspace(name: name, primaryPath: "")
        context.insert(workspace)
        if googleCloud { WorkspaceCapabilityActivation.mutate(workspace) { $0.enableCapability(Self.googleCloud) } }
        return workspace
    }

    /// - Parameter hasSlot: false for one from before each connection had a
    ///   place of its own in the Keychain.
    func connection(_ name: String = "Example tickets", hasSlot: Bool = true) -> Connector {
        let connection = Connector(
            name: name, serviceType: "tracker", baseURL: "https://tracker.example.org", authMethod: "basic")
        connection.credentialKeys = ["TRACKER_EMAIL", "TRACKER_TOKEN"]
        connection.isGlobal = true
        connection.credentialNamespaceID = hasSlot ? UUID() : nil
        connection.updatedAt = clock.now
        context.insert(connection)
        return connection
    }

    /// What every save of a key does to the connection.
    func replaceKey(of connection: Connector) {
        connection.credentialNamespaceID = UUID()
        connection.updatedAt = clock.now
    }

    /// The button of the form for a new key.
    func save(_ key: String, for problem: CapabilityProblem) -> String? {
        model.saveKeys(["TRACKER_TOKEN": key], for: problem, modelContext: context)
    }

    /// A task that a launch check stopped for the key of a connection, as the
    /// store has it.
    func stoppedTask(
        by problem: CapabilityProblem, in workspace: Workspace, secondsAgo: TimeInterval = 0
    ) async throws -> AgentTask {
        let connection = try PluginOperations.account(try #require(problem.connectionID), in: context)
        let date = clock.now.addingTimeInterval(-secondsAgo)
        let task = AgentTask(title: "Example task", goal: "example", workspace: workspace)
        let run = TaskRun(task: task)
        context.insert(task)
        context.insert(run)
        task.status = .failed
        let items = CapabilityStopFixture.key(
            of: connection.id, slot: connection.credentialNamespaceID, at: date, workspace: workspace.id).items
        context.insert(TaskEvent.structuredPayloadEvent(
            task: task, eventType: TaskEventTypes.System.runtimeLaunchBlocked,
            payload: CapabilityStopPayload(title: "", items: items), run: run))
        let request = TaskTurnRequest(task: task, messageEventID: UUID(), sequence: 1, state: .failed)
        request.terminalReason = CapabilityStopReason.connectionCheckFailed.rawValue
        request.runID = run.id
        request.terminalAt = date
        context.insert(request)
        try context.save()
        stops.update(candidates: [.init(
            owner: task.persistentModelID, taskID: task.id, workspaceID: workspace.id, updatedAt: task.updatedAt
        )], container: container)
        await stops.waitUntilRead()
        return task
    }

    /// One check from start to end.
    func check(_ workspace: Workspace) async {
        model.recheck(workspace, isForced: true)
        await model.waitForCheck(of: workspace.id)
    }

    /// Lets the cache of the Mac's answers get old.
    func waitOutTheCache() { clock.advance(by: PreflightCache.defaultTTL + 1) }

    /// Polls, with a limit.
    func eventually(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<2_000 {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(2))
        }
        return condition()
    }
}
