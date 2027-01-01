import Foundation
import SwiftData
import Testing
import ASTRACore
import ASTRAModels
import ASTRAPersistence
@testable import ASTRA

/// Why failed tasks failed: read from their newest request, away from the main
/// actor, and forgotten at once when the person acts.
@Suite("Capability stops")
@MainActor
struct CapabilityStopsTests {
    @MainActor
    private final class Store {
        let container: ModelContainer
        var context: ModelContext { container.mainContext }
        let stops = CapabilityStops(attempts: 3, pause: .milliseconds(1))
        let workspace = Workspace(name: "Example reports", primaryPath: "")

        init() throws {
            container = try ModelContainer(
                for: ASTRASchema.current, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
            context.insert(workspace)
        }

        @discardableResult
        func failedTask(_ title: String = "Example task") -> AgentTask {
            let task = AgentTask(title: title, goal: "example", workspace: workspace)
            context.insert(task)
            task.status = .failed
            return task
        }

        @discardableResult
        func request(
            _ task: AgentTask, _ sequence: Int = 1, reason: String?, state: TaskTurnRequestState = .failed,
            runID: UUID? = UUID()
        ) -> TaskTurnRequest {
            let request = TaskTurnRequest(task: task, messageEventID: UUID(), sequence: sequence, state: state)
            request.terminalReason = reason
            request.runID = runID
            request.terminalAt = state.isTerminal ? Date(timeIntervalSince1970: 1_800_000_000) : nil
            context.insert(request)
            return request
        }

        func candidate(_ task: AgentTask, isShared: Bool = false) -> CapabilityStopReader.Candidate {
            .init(
                owner: task.persistentModelID, taskID: task.id, workspaceID: task.workspace?.id,
                updatedAt: task.updatedAt, isShared: isShared)
        }

        func read(_ tasks: [AgentTask], isShared: Bool = false) async throws {
            try context.save()
            stops.update(candidates: tasks.map { candidate($0, isShared: isShared) }, container: container)
            await stops.waitUntilRead()
        }
    }

    // MARK: Which tasks

    @Test("Every reason of a capability blocks a task, and no other reason does")
    func reasons() async throws {
        let store = try Store()
        let blocked = CapabilityStopReason.allCases.map { reason in
            let task = store.failedTask(reason.rawValue)
            store.request(task, reason: reason.rawValue)
            return task
        }
        let others = ["runtime_readiness_failed", "error", nil].map { reason in
            let task = store.failedTask()
            store.request(task, reason: reason)
            return task
        }
        let neverSent = store.failedTask()
        try await store.read(blocked + others + [neverSent])
        #expect(blocked.map { store.stops[$0]?.reason } == CapabilityStopReason.allCases)
        #expect((others + [neverSent]).allSatisfy { store.stops[$0] == nil })
    }

    @Test("Only the newest request counts")
    func newestRequest() async throws {
        let store = try Store()
        let repaired = store.failedTask()
        store.request(repaired, 1, reason: CapabilityStopReason.sessionExpired.rawValue)
        store.request(repaired, 2, reason: "error")
        let blockedAgain = store.failedTask()
        store.request(blockedAgain, 1, reason: "error")
        store.request(blockedAgain, 2, reason: CapabilityStopReason.connectionCheckFailed.rawValue)
        try await store.read([repaired, blockedAgain])
        #expect(store.stops[repaired] == nil)
        #expect(store.stops[blockedAgain]?.reason == .connectionCheckFailed)
    }

    @Test("Many tasks are answered together, each with its own answer")
    func manyTasks() async throws {
        let store = try Store()
        // More than one query can name.
        let count = TaskTurnRequestOwnership.candidateLookupBatch * 2 + 7
        let tasks = (0..<count).map { store.failedTask("Example task \($0)") }
        for (index, task) in tasks.enumerated() {
            store.request(task, 1, reason: "error")
            store.request(task, 2, reason: index.isMultiple(of: 3) ? CapabilityStopReason.resourcesMissing.rawValue : "error")
        }
        try await store.read(tasks)
        let blocked = tasks.enumerated().filter { store.stops[$0.element] != nil }.map(\.offset)
        #expect(blocked == Array(stride(from: 0, to: count, by: 3)))
    }

    @Test("A task that is resumed, answered or closed is not blocked any more, without a read")
    func forgottenAtOnce() async throws {
        let store = try Store()
        let (resumed, open) = (store.failedTask("Resumed"), store.failedTask("Open"))
        for task in [resumed, open] { store.request(task, reason: CapabilityStopReason.sessionExpired.rawValue) }
        try await store.read([resumed, open])
        #expect(store.stops.byTask.count == 2)
        store.stops.update(candidates: [store.candidate(open)], container: store.container)
        // Nothing was awaited since.
        #expect(store.stops[resumed] == nil)
        #expect(store.stops[open] != nil)
    }

    @Test("A change of a task that is still blocked does not take its mark away")
    func renamed() async throws {
        let store = try Store()
        let task = store.failedTask()
        store.request(task, reason: CapabilityStopReason.sessionExpired.rawValue)
        try await store.read([task])
        task.title = "New name"
        task.updatedAt = Date(timeIntervalSince1970: 1_800_000_100)
        try store.context.save()
        store.stops.update(candidates: [store.candidate(task)], container: store.container)
        #expect(store.stops[task] != nil)
        await store.stops.waitUntilRead()
        #expect(store.stops[task] != nil)
    }

    @Test("A state that is not saved yet is waited for, and not guessed")
    func unsaved() async throws {
        let store = try Store()
        let task = store.failedTask()
        store.request(task, reason: "error")
        try store.context.save()
        let candidate = CapabilityStopReader.Candidate(
            owner: task.persistentModelID, taskID: task.id, workspaceID: nil,
            updatedAt: task.updatedAt.addingTimeInterval(1))
        let answers = try CapabilityStopReader.stops(of: [candidate], in: ModelContext(store.container))
        #expect(answers.isEmpty)
    }

    @Test("Two imported copies with one ID each have their own answer")
    func copies() async throws {
        let store = try Store()
        let (original, copy) = (store.failedTask("Original"), store.failedTask("Copy"))
        copy.id = original.id
        try store.context.save()
        for (task, reason) in [(original, CapabilityStopReason.sessionExpired.rawValue), (copy, "error")] {
            let request = store.request(task, reason: reason)
            request.executionPolicySnapshotJSON = TaskTurnOwnerBinding.rebinding(nil, to: task)
        }
        try await store.read([original, copy], isShared: true)
        #expect(store.stops[original]?.reason == .sessionExpired)
        #expect(store.stops[copy] == nil)
    }

    // MARK: What the run recorded

    @Test("The event of the run says which connection, and an event of an older run does not")
    func recordedConnection() async throws {
        let store = try Store()
        let task = store.failedTask()
        let connection = UUID()
        let (older, newest) = (TaskRun(task: task), TaskRun(task: task))
        for run in [older, newest] { store.context.insert(run) }
        for (run, id) in [(older, UUID()), (newest, connection)] {
            store.context.insert(TaskEvent.structuredPayloadEvent(
                task: task, eventType: TaskEventTypes.System.runtimeLaunchBlocked,
                payload: CapabilityStopPayload(title: "Example tickets did not pass its check.", items: [
                    .init(packageID: ExampleTracker.id, packageName: "Example tracker", need: .key,
                          repairID: CapabilityProblem.keyRepairID(of: id), connectionID: id, connectionName: "Example tickets")
                ]), run: run))
        }
        store.request(task, reason: CapabilityStopReason.connectionCheckFailed.rawValue, runID: newest.id)
        try await store.read([task])
        let stop = try #require(store.stops[task])
        #expect(stop.items.map(\.connectionID) == [connection])
        #expect(stop.stateText == "Needs a key")
        #expect(stop.sentence == "Example tickets needs a new key.")
        #expect(stop.hasNotice)
    }

    @Test("A stopped sign-in has the command of its run; one that ASTRA cannot repair keeps its own message")
    func recordedSignIn() async throws {
        let store = try Store()
        func task(_ context: RuntimeRepairContext) -> AgentTask {
            let task = store.failedTask()
            let run = TaskRun(task: task)
            store.context.insert(run)
            store.context.insert(TaskEvent(
                task: task, eventType: TaskEventTypes.System.runtimeRepairContext, payload: context.encoded(), run: run))
            store.request(task, reason: CapabilityStopReason.sessionExpired.rawValue, runID: run.id)
            return task
        }
        let signIn = task(.init(
            providerBinary: "gcloud", message: "The sign-in expired.",
            repair: CLISessionExpiryClassifier.googleCloud.repair, offersAction: true))
        let manual = task(.manualReview(message: "Review it."))
        try await store.read([signIn, manual])

        let stop = try #require(store.stops[signIn])
        #expect(stop.repairs == ["sign-in:gcloud auth login": .signIn])
        #expect(stop.stateText == "Needs sign-in")
        #expect(stop.signInProblem?.capabilityName == "Google Cloud")
        #expect(stop.hasNotice)
        // It needs the person all the same.
        #expect(store.stops[manual] != nil)
        #expect(store.stops[manual]?.hasNotice == false)
    }

    // MARK: Repaired

    @Test("After the repair the task still waits, and says that it can be resumed")
    func repaired() async throws {
        let store = try Store()
        let task = store.failedTask()
        let run = TaskRun(task: task)
        store.context.insert(run)
        store.context.insert(TaskEvent(
            task: task, eventType: TaskEventTypes.System.runtimeRepairContext,
            payload: RuntimeRepairContext(
                providerBinary: "gcloud", message: "", repair: CLISessionExpiryClassifier.googleCloud.repair,
                offersAction: true).encoded(), run: run))
        store.request(task, reason: CapabilityStopReason.sessionExpired.rawValue, runID: run.id)
        try await store.read([task])
        let stopped = try #require(store.stops[task]).date
        let id = "sign-in:gcloud auth login"

        store.stops.note(working: [id: .init(checkedAt: stopped.addingTimeInterval(-1))], broken: [])
        #expect(store.stops[task]?.isRepaired == false)
        store.stops.note(working: [id: .init(checkedAt: stopped.addingTimeInterval(1))], broken: [])
        #expect(store.stops[task]?.isRepaired == true)
        #expect(store.stops[task]?.stateText == "Ready to resume")
        store.stops.note(working: [:], broken: [id])
        #expect(store.stops[task]?.isRepaired == false)
    }

    @Test("A key that is only there does not repair a refusal; a new one can be tried, and works when the service took it")
    func newKey() async throws {
        let store = try Store()
        let task = store.failedTask()
        let run = TaskRun(task: task)
        let connection = UUID()
        let refused = UUID()
        store.context.insert(run)
        store.context.insert(TaskEvent.structuredPayloadEvent(
            task: task, eventType: TaskEventTypes.System.runtimeLaunchBlocked,
            payload: CapabilityStopPayload(title: "", items: CapabilityStopFixture.key(
                of: connection, slot: refused, at: Date(), workspace: nil).items), run: run))
        store.request(task, reason: CapabilityStopReason.connectionCheckFailed.rawValue, runID: run.id)
        try await store.read([task])
        let stopped = try #require(store.stops[task]).date
        let id = CapabilityProblem.keyRepairID(of: connection)
        let later = stopped.addingTimeInterval(60)
        func note(_ key: CapabilityStops.Works.Key) {
            store.stops.note(working: [id: .init(checkedAt: later, key: key)], broken: [])
        }

        note(.init(slot: refused, acceptedAt: stopped.addingTimeInterval(-60)))
        #expect(store.stops[task]?.isRepaired == false)
        #expect(store.stops[task]?.hasNewKey == false)
        #expect(store.stops[task]?.stateText == "Needs a key")

        note(.init(slot: UUID()))
        #expect(store.stops[task]?.isRepaired == false)
        #expect(store.stops[task]?.hasNewKey == true)
        #expect(store.stops[task]?.stateText == "Ready to resume")
        #expect(store.stops[task]?.sentence == "Example tickets has a new key. Resume to try again.")

        note(.init(slot: UUID(), acceptedAt: later))
        #expect(store.stops[task]?.isRepaired == true)
        #expect(store.stops[task]?.hasNewKey == false)

        // The service can take the same key again.
        note(.init(slot: refused, acceptedAt: later))
        #expect(store.stops[task]?.isRepaired == true)
        store.stops.note(working: [:], broken: [id])
        #expect(store.stops[task]?.isRepaired == false)
    }

    @Test("A stop without the place of its key never takes a changed connection for a new key")
    func unknownSlot() async throws {
        let store = try Store()
        let task = store.failedTask()
        let run = TaskRun(task: task)
        let connection = UUID()
        // As it was written before the event had the place of the key.
        let item = """
            {"packageID":"example-tracker","packageName":"Example tracker","need":"key",\
            "repairID":"\(CapabilityProblem.keyRepairID(of: connection))","connectionID":"\(connection.uuidString)",\
            "connectionName":"Example tickets"}
            """
        store.context.insert(run)
        store.context.insert(TaskEvent(
            task: task, eventType: TaskEventTypes.System.runtimeLaunchBlocked,
            payload: """
                {"kind":"\(TaskRunLaunchBlockPayload.Kind.policyDiagnostic.rawValue)","title":"","message":"",\
                "missingCapabilities":[],"capabilities":[\(item)]}
                """, run: run))
        store.request(task, reason: CapabilityStopReason.connectionCheckFailed.rawValue, runID: run.id)
        try await store.read([task])
        let stop = try #require(store.stops[task])
        #expect(stop.items.map(\.connectionID) == [connection])
        let id = CapabilityProblem.keyRepairID(of: connection)
        let later = stop.date.addingTimeInterval(60)

        store.stops.note(working: [id: .init(checkedAt: later, key: .init(slot: UUID()))], broken: [])
        #expect(store.stops[task]?.hasNewKey == false)
        #expect(store.stops[task]?.isRepaired == false)
        store.stops.note(working: [id: .init(checkedAt: later, key: .init(slot: UUID(), savedAt: later))], broken: [])
        #expect(store.stops[task]?.hasNewKey == true)
        store.stops.note(working: [id: .init(checkedAt: later, key: .init(slot: UUID(), acceptedAt: later))], broken: [])
        #expect(store.stops[task]?.isRepaired == true)
    }
}

/// What the launch checks record.
@Suite("Capability stop event")
@MainActor
struct CapabilityStopEventTests {
    @Test("The task still fails as before, and the event names the capability without a message of the service")
    func event() throws {
        let container = try ModelContainer(
            for: ASTRASchema.current, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = container.mainContext
        let task = AgentTask(title: "Example task", goal: "example")
        let run = TaskRun(task: task)
        context.insert(task)
        context.insert(run)
        let connection = Connector(name: "Example tickets", serviceType: "tracker", authMethod: "basic")
        connection.originPackageID = ExampleTracker.id
        connection.credentialNamespaceID = UUID()
        let issue = ConnectorPreflightIssue(
            connectorID: connection.id, connectorName: connection.name, serviceType: "tracker",
            message: "Service authentication failed: token example-secret is not valid")

        AgentRuntimeLaunchPreflight.finishPreLaunchFailure(
            task: task, run: run, modelContext: context, reason: "connector_preflight_failed", payload: "Not reachable",
            capabilityStop: .connection(issue, connectors: [connection], workspace: nil))

        #expect(task.status == .failed)
        #expect(run.status == .failed)
        #expect(run.stopReason == "connector_preflight_failed")
        let types = [TaskEventTypes.System.runtimeLaunchBlocked.rawValue]
        let events = try context.fetch(FetchDescriptor<TaskEvent>(predicate: #Predicate { types.contains($0.type) }))
        let payload = try #require(events.first).payload
        #expect(events.count == 1)
        #expect(events.first?.run?.id == run.id)
        #expect(!payload.contains("example-secret"))
        let item = try #require(CapabilityStopPayload.decode(from: payload)?.capabilities.first)
        #expect(item.packageID == ExampleTracker.id)
        #expect(item.need == .key)
        #expect(item.connectionID == connection.id)
        #expect(item.repairID == CapabilityProblem.keyRepairID(of: connection.id))
        #expect(item.keySlot == connection.credentialNamespaceID)
        // Who knows only the fields of before can still read it.
        let known = try #require(TaskRunLaunchBlockPayload.decode(from: payload))
        #expect(known.kind == .policyDiagnostic)
        #expect(known.suggestedRuntimeID == nil)
    }

    @Test("Only a refused or missing key asks for a key", arguments: [
        ("Jira rejected the credentials for Example.", true),
        ("Missing Keychain value for TRACKER_TOKEN", true),
        ("The service answered HTTP 401.", true),
        ("The request timed out.", false),
        ("The service answered HTTP 503.", false),
        ("The address is not valid.", false)
    ])
    func needsKey(message: String, expected: Bool) {
        #expect(CapabilityStopPayload.saysKeyIsWrong(message) == expected)
    }

    @Test("A capability that is not complete says what it needs, and the repair is the one of the workspace")
    func resources() throws {
        let package = try #require(PluginCatalog.builtInPackages.first { $0.id == "gcloud-workflow" })
        let login = try #require(package.prerequisites.first { $0.displayName == "Google Cloud login" })
        let issues = [
            CapabilityRuntimeIntegrityIssue(
                packageID: package.id, packageName: package.name, source: .enabledPackage,
                resourceKind: .skill, resourceName: "Example", message: "Skill is not there."),
            CapabilityRuntimeIntegrityIssue(
                packageID: package.id, packageName: package.name, source: .enabledPackage,
                resourceKind: .executable, resourceName: login.displayName, message: "Not signed in.")
        ]
        let payload = CapabilityStopPayload.resources(
            issues, packages: [package], statuses: [login.id: .unauthenticated(detail: "no active account")], connectors: [])
        #expect(payload.capabilities.map(\.need) == [.signIn, .setup])
        #expect(payload.capabilities.first?.repairID == "sign-in:gcloud auth login")
        #expect(payload.missingCapabilities == ["Google Cloud", "Google Cloud"])
    }
}
