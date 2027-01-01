import Combine
import Foundation
import Observation
import SwiftData
import ASTRACore
import ASTRAModels

/// Which capabilities need the person, and how far each repair is. One for the
/// app: a sign-in and a program belong to the Mac and a key to its connection,
/// so one repair makes every workspace well.
///
/// It checks the workspaces that are on screen, and all that are in use for the
/// list of all capabilities. An archived one asks for nothing. The last answer of a workspace stays while a new check
/// runs, and while a check gets no answer.
@MainActor
@Observable
final class CapabilityAttentionModel {
    /// The tasks that stopped for a capability.
    let stops: CapabilityStops

    /// By workspace. No entry before the first check.
    private var answers: [UUID: [CapabilityProblem]] = [:]
    /// By `CapabilityProblem.repairID`. No entry means `.ask`.
    private var steps: [String: CapabilityRepairStep] = [:]
    /// What works again since a moment, so that the notice can say it.
    private var repaired: [UUID: [CapabilityProblem]] = [:]
    /// Hidden by the person in one workspace, until a task there needs it.
    private var hidden: [UUID: Set<String>] = [:]

    @ObservationIgnored private let cache: PreflightCache
    @ObservationIgnored private let actions: CapabilityAttentionActions
    @ObservationIgnored private var onScreen: [ObjectIdentifier: (workspace: Workspace, views: Int)] = [:]
    @ObservationIgnored private var checks: [UUID: Check] = [:]
    @ObservationIgnored private var checkedAt: [UUID: Date] = [:]
    @ObservationIgnored private var items: [UUID: [CapabilityAttentionProbe.Item]] = [:]
    /// By connection: what was heard last about its key.
    @ObservationIgnored private var keyRecords: [UUID: KeyRecord] = [:]
    /// The new places of keys that a service was asked about by itself.
    @ObservationIgnored private var askedSlots: Set<UUID> = []
    /// The one of the windows, to find a connection that another page checked.
    @ObservationIgnored private weak var modelContext: ModelContext?
    @ObservationIgnored private var repairs: [String: Repair] = [:]
    @ObservationIgnored private let startedAt: Date
    /// Empties the cache and then checks again, after a repair or a stop.
    @ObservationIgnored private var refreshing: Task<Void, Never>?

    private struct Check {
        let id = UUID()
        let task: Task<Void, Never>
    }

    private struct KeyRecord {
        enum State {
            case refused, accepted
            /// In a notice, and nobody could check it.
            case saved
        }

        let state: State
        /// Which key: see `CapabilityStopPayload.Item.keySlot`.
        let slot: UUID?
        let date: Date

        /// A connection from before there were slots gets its first one with a
        /// new key, and also with a new address. So it can be the refused key.
        func refuses(_ current: UUID?) -> Bool { state == .refused && (slot == nil || slot == current) }
        func isUncertain(about current: UUID?) -> Bool { state == .refused && slot == nil && current != nil }
    }

    private struct Repair {
        var coordinator: PluginRepairCoordinator?
        var phases: AnyCancellable?
        var task: Task<Void, Never>?

        @MainActor func cancel() {
            coordinator?.cancelAll()
            task?.cancel()
        }
    }

    /// The app becomes active many times a minute, and each check starts
    /// programs.
    static let activationPause: TimeInterval = 15
    /// The list of all capabilities asks about every workspace each time it
    /// opens.
    static let listPause: TimeInterval = 300
    /// How old an answer of the shared cache can be.
    private static let cacheAge = PreflightCache.defaultTTL * 2

    init(
        cache: PreflightCache,
        actions: CapabilityAttentionActions = CapabilityAttentionActions(),
        stops: CapabilityStops? = nil
    ) {
        self.cache = cache
        self.actions = actions
        startedAt = actions.now()
        self.stops = stops ?? CapabilityStops()
        self.stops.onNewStops = { [weak self] in self?.tasksStopped($0) }
    }

    // MARK: What is broken now

    func problems(in workspace: Workspace) -> [CapabilityProblem] {
        workspace.isInUse ? problems(in: workspace.id) : []
    }

    /// Empty too while nothing was checked yet: see `isChecked(_:)`.
    func problems(in workspaceID: UUID) -> [CapabilityProblem] { answers[workspaceID] ?? [] }

    func isChecked(_ workspaceID: UUID) -> Bool { answers[workspaceID] != nil }

    /// From any workspace that was checked since ASTRA started.
    func problem(forConnection id: UUID) -> CapabilityProblem? {
        answers.values.lazy.compactMap { $0.first { $0.connectionID == id } }.first
    }

    func problem(forConnection id: UUID, in workspaceID: UUID) -> CapabilityProblem? {
        answers[workspaceID]?.first { $0.connectionID == id }
    }

    /// The sign-in or the program of a capability, and never one of its
    /// connections.
    func problem(forCapability packageID: String) -> CapabilityProblem? {
        answers.values.lazy.compactMap { $0.first { $0.packageID == packageID && $0.connectionID == nil } }.first
    }

    func problem(forCapability packageID: String, in workspaceID: UUID) -> CapabilityProblem? {
        answers[workspaceID]?.first { $0.packageID == packageID && $0.connectionID == nil }
    }

    func step(of problem: CapabilityProblem) -> CapabilityRepairStep { steps[problem.repairID] ?? .ask }

    // MARK: The notice above the composer

    /// One at a time: the one under repair, or the first that is not hidden.
    func composerNotice(in workspaceID: UUID) -> CapabilityProblem? {
        let hidden = hidden[workspaceID] ?? []
        let candidates = (repaired[workspaceID] ?? []) + problems(in: workspaceID)
        return candidates.first { steps[$0.repairID] != nil && !hidden.contains($0.repairID) }
            ?? candidates.first { !hidden.contains($0.repairID) }
    }

    func hide(_ problem: CapabilityProblem, in workspaceID: UUID) {
        hidden[workspaceID, default: []].insert(problem.repairID)
    }
}

// MARK: - Checks

extension CapabilityAttentionModel {
    /// A window shows this workspace. Call `disappeared(_:)` once for each time.
    func appeared(_ workspace: Workspace) {
        let key = ObjectIdentifier(workspace)
        onScreen[key] = (workspace, (onScreen[key]?.views ?? 0) + 1)
        recheck(workspace)
    }

    func disappeared(_ workspace: Workspace) {
        let key = ObjectIdentifier(workspace)
        guard let shown = onScreen[key] else { return }
        onScreen[key] = shown.views > 1 ? (shown.workspace, shown.views - 1) : nil
    }

    /// Returns at once, and keeps the old answer until the new one is there.
    /// Without `isForced` a check that is only seconds old is enough.
    func recheck(_ workspace: Workspace, isForced: Bool = false) {
        guard workspace.isLive else { return }
        let id = workspace.id
        guard !workspace.isArchived else { return forget(id) }
        if !isForced {
            guard checks[id] == nil else { return }
            if let last = checkedAt[id], actions.now().timeIntervalSince(last) < Self.activationPause { return }
        }
        checks[id]?.task.cancel()
        let check = Check(task: Task { [weak self] in await self?.check(workspace, id: id) })
        checks[id] = check
    }

    /// Also the workspaces that nobody opened yet. One after another: the
    /// answers about this Mac are shared, so each program starts once.
    func checkAll(_ workspaces: [Workspace]) async {
        for workspace in workspaces where workspace.isInUse {
            let id = workspace.id
            if let last = checkedAt[id], actions.now().timeIntervalSince(last) < Self.listPause { continue }
            recheck(workspace)
            await waitForRunningCheck(of: id)
            if Task.isCancelled { return }
        }
    }

    /// An archived workspace: what was broken there is no notice any more, also
    /// not for the list of all capabilities. A restored one is checked again
    /// when somebody opens it.
    func forget(_ workspaceID: UUID) {
        checks.removeValue(forKey: workspaceID)?.task.cancel()
        checkedAt[workspaceID] = nil
        items[workspaceID] = nil
        hidden[workspaceID] = nil
        if answers[workspaceID] != nil { answers[workspaceID] = nil }
        if repaired[workspaceID] != nil { repaired[workspaceID] = nil }
    }

    /// For tests, and for what needs the answer.
    func waitForCheck(of workspaceID: UUID) async {
        await refreshing?.value
        await waitForRunningCheck(of: workspaceID)
    }

    private func waitForRunningCheck(of workspaceID: UUID) async {
        while let check = checks[workspaceID] {
            await check.task.value
            if checks[workspaceID]?.id == check.id { return }
        }
    }

    private func check(_ workspace: Workspace, id: UUID) async {
        defer { if !Task.isCancelled { checks[id] = nil } }
        let library = await actions.library()
        guard !Task.isCancelled else { return }
        let start = actions.now()
        guard let probe = CapabilityAttentionProbe(workspace: workspace, library: library, isRefused: { [keyRecords] in
            keyRecords[$0.id]?.refuses($0.credentialNamespaceID) == true
        }) else { return }
        modelContext = workspace.modelContext ?? modelContext
        checkedAt[id] = start
        let answer = await probe.answer(
            known: answers[id] ?? [], cache: cache, store: actions.store(), isOnline: actions.isOnline)
        guard !Task.isCancelled else { return }
        items[id] = probe.items
        take(answer, of: id, startedAt: start)
        askAboutUncertainKeys(of: probe.items)
    }

    private func take(_ answer: CapabilityAttentionProbe.Answer, of id: UUID, startedAt start: Date) {
        // While the person signs in, only the coordinator of the repair decides
        // when it works. One check can pass in the middle of a sign-in.
        let underRepair = Set(steps.filter(\.value.isChecking).keys)
        var problems = answer.problems
        for problem in answers[id] ?? [] where underRepair.contains(problem.repairID) {
            if !problems.contains(where: { $0.id == problem.id }) { problems.append(problem) }
        }
        if answers[id] != problems { answers[id] = problems }

        let working = answer.working.union(answer.workingKeys.keys).subtracting(underRepair)
        clear(working, exceptIn: id)
        for repairID in working where steps[repairID].map({ !$0.isDone }) == true { steps[repairID] = nil }

        var works: [String: CapabilityStops.Works] = [:]
        for repairID in working {
            let key = answer.workingKeys[repairID].map { self.key(of: $0.id, slot: $0.credentialNamespaceID) }
            works[repairID] = .init(checkedAt: start, key: key)
        }
        stops.note(working: works, broken: Set(answer.problems.map(\.repairID)))
    }

    /// What is known about the key that is in this slot.
    private func key(of connection: UUID, slot: UUID?) -> CapabilityStops.Works.Key {
        guard let record = keyRecords[connection], record.slot == slot else { return .init(slot: slot) }
        return .init(
            slot: slot, acceptedAt: record.state == .accepted ? record.date : nil,
            savedAt: record.state == .saved ? record.date : nil)
    }

    private func clear(_ repairIDs: Set<String>, exceptIn id: UUID? = nil) {
        for (workspaceID, problems) in answers where workspaceID != id {
            let left = problems.filter { !repairIDs.contains($0.repairID) }
            if left.count != problems.count { answers[workspaceID] = left }
        }
    }

    private func tasksStopped(_ new: [CapabilityStop]) {
        // A check that began before the stop, and what the cache holds from
        // then, say that everything works.
        var stale: Set<String> = []
        var hasRefusedKey = false
        for stop in new {
            if let workspaceID = stop.workspaceID { hidden[workspaceID]?.subtract(stop.repairs.keys) }
            if let binary = stop.repair?.checkBinary, actions.now().timeIntervalSince(stop.date) < Self.cacheAge {
                stale.insert(binary)
            }
            // An older refusal can be over by now. The service is asked again
            // when the person opens that task.
            guard stop.reason == .connectionCheckFailed, stop.date >= startedAt else { continue }
            for item in stop.items where item.need == .key {
                guard let id = item.connectionID, keyRecords[id].map({ $0.date < stop.date }) ?? true else { continue }
                // A run that began with the key of before says nothing about
                // the one that is there now.
                if let used = item.keySlot, let current = slot(of: id, in: modelContext), used != current { continue }
                keyRecords[id] = KeyRecord(state: .refused, slot: item.keySlot, date: stop.date)
                hasRefusedKey = true
            }
        }
        guard hasRefusedKey || !stale.isEmpty else { return }
        refresh(forgetting: stale)
    }

    /// The workspaces off screen are checked when they open. Until then they
    /// say what is known now.
    private func refresh(forgetting binaries: Set<String>) {
        let earlier = refreshing
        refreshing = Task { [weak self, cache] in
            await earlier?.value
            for binary in binaries { await cache.invalidate(binary: binary) }
            guard let self else { return }
            for shown in self.onScreen.values where shown.workspace.isLive {
                // A slow sign-in check that runs already must not start again
                // for a key.
                if binaries.isEmpty { await self.waitForRunningCheck(of: shown.workspace.id) }
                self.recheck(shown.workspace, isForced: true)
            }
        }
    }
}

// MARK: - Repair

extension CapabilityAttentionModel {
    /// The button of a problem. Nothing happens outside of ASTRA yet: the
    /// person sees the command, the page or the field first.
    func begin(_ problem: CapabilityProblem) {
        switch problem.need {
        case .key:
            steps[problem.repairID] = .confirm
        case .signIn, .program:
            if problem.repair?.executionCommand != nil || problem.repair?.url != nil {
                steps[problem.repairID] = .confirm
            } else {
                checkAgain(problem)
            }
        case .keyUnreadable:
            // The Keychain was asked once more and still said no. After an
            // update of ASTRA it never will, and only a new entry helps.
            if case .failed = step(of: problem) { steps[problem.repairID] = .confirm } else { checkAgain(problem) }
        case .setup, .access:
            checkAgain(problem)
        }
    }

    func cancel(_ problem: CapabilityProblem) {
        repairs.removeValue(forKey: problem.repairID)?.cancel()
        steps[problem.repairID] = nil
    }

    /// Runs the command in Terminal, or opens the page, and asks every few
    /// seconds until it works. It goes on when the person opens another page.
    ///
    /// - Parameter prepare: gives the repair as the stopped run needs it.
    func run(_ problem: CapabilityProblem, prepare: (@MainActor () async -> RepairAction?)? = nil) {
        guard case .confirm = step(of: problem) else { return }
        guard let prepare else { return launch(problem.repair, for: problem) }
        steps[problem.repairID] = .checking(isCopied: false)
        start(for: problem) { [weak self] in
            let repair = await prepare()
            guard !Task.isCancelled else { return }
            self?.launch(repair, for: problem)
        }
    }

    private func launch(_ repair: RepairAction?, for problem: CapabilityProblem) {
        let repairID = problem.repairID
        guard let repair, repair.executionCommand != nil || repair.url != nil else {
            return fail(problem, .notStarted)
        }
        var outcome = RepairActionRunner.Outcome.refused
        let coordinator = actions.makeCoordinator { [actions] in
            outcome = actions.run($0)
            return outcome
        }
        steps[repairID] = .checking(isCopied: false)
        coordinator.start(repair, owner: repairID) { [weak self] in self?.succeed(problem) }
        guard coordinator.phase(for: repair, owner: repairID) != .refused else { return fail(problem, .notStarted) }
        if outcome == .copied { steps[repairID] = .checking(isCopied: true) }
        repairs[repairID] = Repair(
            coordinator: coordinator,
            phases: coordinator.$phases.sink { [weak self] phases in
                if phases.values.contains(.timedOut) { self?.fail(problem, .stillBroken) }
            }
        )
    }

    /// - Parameter values: by the key of `problem.fields`.
    /// - Returns: why they could not be saved, or nil. The step does not
    ///   change then, so that the form keeps what the person typed.
    func saveKeys(_ values: [String: String], for problem: CapabilityProblem, modelContext: ModelContext) -> String? {
        guard let connection = problem.connectionID else { return nil }
        do {
            try actions.saveKeys(values, connection, modelContext)
        } catch {
            return CapabilityCatalogActionService.message(for: error)
        }
        let slot = slot(of: connection, in: modelContext)
        steps[problem.repairID] = .checking(isCopied: false)
        start(for: problem) { [weak self, actions] in
            let answer = await actions.askConnection(connection, modelContext)
            guard !Task.isCancelled, let self else { return }
            guard answer.isCurrent else {
                // Another window changed the connection meanwhile, so this says
                // nothing about it. The button is back, and the service is
                // asked about what is there now.
                self.repairs[problem.repairID] = nil
                self.steps[problem.repairID] = nil
                await self.askService(about: connection, modelContext: modelContext)
                return self.refresh(forgetting: [])
            }
            let check = answer.check
            let now = actions.now()
            switch check.result {
            case .works:
                self.keyRecords[connection] = KeyRecord(state: .accepted, slot: slot, date: now)
                self.succeed(problem)
            case .keyRefused:
                self.keyRecords[connection] = KeyRecord(state: .refused, slot: slot, date: now)
                self.fail(problem, .keyRefused)
            case .keyMissing, .keyUnreadable:
                self.fail(problem, .notSaved(check.sentence))
            case .noAnswer, .serviceError, .addressProblem, .notCheckable:
                self.keyRecords[connection] = KeyRecord(state: .saved, slot: slot, date: now)
                self.succeed(problem, unchecked: check.sentence)
            }
        }
        return nil
    }

    /// For what the person repairs outside: they open the Keychain or Docker,
    /// and ASTRA looks again.
    private func checkAgain(_ problem: CapabilityProblem) {
        steps[problem.repairID] = .checking(isCopied: false)
        let workspaces = answers.filter { $0.value.contains { $0.repairID == problem.repairID } }.map(\.key)
        let shown = onScreen.values.map(\.workspace).filter { $0.isLive && workspaces.contains($0.id) }
        start(for: problem) { [weak self, cache, actions] in
            if let binary = problem.repair?.checkBinary { await cache.invalidate(binary: binary) }
            guard let self, !Task.isCancelled else { return }
            var works = false
            if let repair = problem.repair, repair.checkBinary != nil {
                works = await actions.check(repair)
            } else if let connection = problem.connectionID {
                works = await self.canReadKeys(of: connection)
            }
            guard !Task.isCancelled else { return }
            if works { self.succeed(problem) } else { self.fail(problem, .stillBroken) }
            for workspace in shown { self.recheck(workspace, isForced: true) }
        }
    }

    private func canReadKeys(of connection: UUID) async -> Bool {
        guard let known = items.values.lazy.flatMap({ $0 }).flatMap(\.connections)
            .first(where: { $0.account.id == connection }) else { return false }
        let store = actions.store()
        let status = await Task.detached(priority: .userInitiated) {
            PluginCredentialReadiness.load([known.account], store: store).accounts[connection]
        }.value
        guard let status else { return false }
        return Set(known.required).isDisjoint(with: status.missingKeys + status.unavailableKeys)
    }

    private func start(for problem: CapabilityProblem, _ work: @escaping @MainActor () async -> Void) {
        repairs.removeValue(forKey: problem.repairID)?.cancel()
        repairs[problem.repairID] = Repair(task: Task { await work() })
    }

    private func fail(_ problem: CapabilityProblem, _ failure: CapabilityRepairFailure) {
        repairs[problem.repairID] = nil
        steps[problem.repairID] = .failed(failure)
    }

    /// It is repaired, everywhere. The notice says so for a moment.
    ///
    /// - Parameter unchecked: why nobody could check a key that is saved.
    func succeed(_ problem: CapabilityProblem, unchecked: String? = nil) {
        let repairID = problem.repairID
        repairs[repairID] = nil
        steps[repairID] = .done(unchecked: unchecked)
        for (workspaceID, problems) in answers {
            let gone = problems.filter { $0.repairID == repairID }
            if let first = gone.first { repaired[workspaceID, default: []].append(first) }
        }
        clear([repairID])
        let key = problem.connectionID.flatMap { id in keyRecords[id].map { self.key(of: id, slot: $0.slot) } }
        stops.note(working: [repairID: .init(checkedAt: actions.now(), key: key)], broken: [])
        // The cache would say "signed out" for half a minute more.
        refresh(forgetting: Set([problem.repair?.checkBinary].compactMap { $0 }))
        Task { [weak self, actions] in
            try? await Task.sleep(for: actions.showsRepaired)
            self?.forgetRepaired(repairID)
        }
    }

    private func forgetRepaired(_ repairID: String) {
        for (workspaceID, problems) in repaired {
            let left = problems.filter { $0.repairID != repairID }
            repaired[workspaceID] = left.isEmpty ? nil : left
        }
        if steps[repairID]?.isDone == true { steps[repairID] = nil }
    }

    /// Somebody else asked the service: the page of a connection.
    ///
    /// - Parameter needsKey: true only when the service refused the key, or
    ///   there is none. No answer is not a bad key.
    func connectionChecked(_ id: UUID, needsKey: Bool) {
        serviceAnswered(id, takesKey: !needsKey, slot: slot(of: id, in: modelContext))
    }

    private func slot(of connection: UUID, in modelContext: ModelContext?) -> UUID? {
        modelContext.flatMap { try? PluginOperations.account(connection, in: $0) }?.credentialNamespaceID
    }

    private func serviceAnswered(_ id: UUID, takesKey: Bool, slot: UUID?) {
        let repairID = CapabilityProblem.keyRepairID(of: id)
        guard !repairs.keys.contains(repairID) else { return }
        let now = actions.now()
        keyRecords[id] = KeyRecord(state: takesKey ? .accepted : .refused, slot: slot, date: now)
        guard !takesKey else {
            clear([repairID])
            steps[repairID] = nil
            return stops.note(working: [repairID: .init(checkedAt: now, key: key(of: id, slot: slot))], broken: [])
        }
        stops.note(working: [:], broken: [repairID])
        for (workspaceID, items) in items where problem(forConnection: id, in: workspaceID) == nil {
            for item in items {
                guard let connection = item.connections.first(where: { $0.account.id == id }),
                      let found = CapabilityAttentionRules.keyNeed(
                        required: Set(connection.required), missing: [], unreadable: [], isRefused: true) else { continue }
                answers[workspaceID, default: []].append(.ofConnection(
                    id, name: connection.name, need: found.need, keys: found.keys, package: item.package))
            }
        }
    }
}

// MARK: - The notice of a task

extension CapabilityAttentionModel {
    enum TaskNotice: Equatable {
        case problem(CapabilityProblem)
        /// It works again. Only the person resumes the task.
        case works(name: String)
        /// It is not broken any more, as far as ASTRA can tell.
        case canTryAgain
        /// More than one capability is broken, and the run did not say which
        /// one stopped it.
        case unclear
        /// The first check is not finished.
        case checking(name: String?)
    }

    /// The stop that has a notice in this task. It takes the place of what the
    /// task says about a run that failed, and of nothing else.
    func stop(of task: AgentTask, runID: UUID?) -> CapabilityStop? {
        guard task.isLive, let stop = stops[task], stop.hasNotice, stop.runID == nil || stop.runID == runID,
              task.workspace?.isArchived != true else { return nil }
        return stop
    }

    /// The stop that the dock of the task is about. Its notice stands in the
    /// place of the dock.
    func stop(of task: AgentTask, runID: UUID?, behind dock: TaskDecisionDockPresentation?) -> CapabilityStop? {
        dock?.isAboutFailedRun == true ? stop(of: task, runID: runID) : nil
    }

    func notice(for stop: CapabilityStop) -> TaskNotice {
        let problems = stop.workspaceID.map(problems(in:)) ?? []
        let isChecked = stop.workspaceID.map(isChecked) ?? true
        guard !stop.repairs.isEmpty else {
            if problems.count == 1 { return .problem(problems[0]) }
            if !problems.isEmpty { return .unclear }
            return isChecked ? .canTryAgain : .checking(name: stop.name)
        }
        if let problem = problems.first(where: { stop.repairs[$0.repairID] != nil }) { return .problem(problem) }
        if stop.isRepaired { return .works(name: stop.name ?? "The capability") }
        if stop.hasNewKey { return .canTryAgain }
        // The check of the workspace does not know every sign-in, for example
        // the second one of Google Cloud. The run recorded it.
        if let problem = stop.signInProblem { return .problem(problem) }
        return isChecked ? .canTryAgain : .checking(name: stop.name)
    }

    /// The person opened a task that stopped. What stopped it can be over: they
    /// may have signed in elsewhere since, or the service takes the key again.
    func opened(_ stop: CapabilityStop, modelContext: ModelContext) async {
        guard !stop.isRepaired else { return }
        if stop.reason == .connectionCheckFailed { return await askService(about: stop, modelContext: modelContext) }
        guard let problem = stop.signInProblem, let repair = problem.repair, step(of: problem) == .ask else { return }
        let start = actions.now()
        guard await actions.check(repair), !Task.isCancelled else { return }
        stops.note(working: [problem.repairID: .init(checkedAt: start)], broken: [])
    }

    private func askService(about stop: CapabilityStop, modelContext: ModelContext) async {
        guard let connection = stop.items.first(where: { $0.need == .key })?.connectionID,
              let workspaceID = stop.workspaceID else { return }
        // The check of the workspace knows a key that is missing without asking.
        await waitForCheck(of: workspaceID)
        guard !Task.isCancelled,
              items[workspaceID]?.contains(where: { $0.connections.contains { $0.account.id == connection } }) == true
        else { return }
        let isUncertain = keyRecords[connection]?.isUncertain(about: slot(of: connection, in: modelContext)) == true
        guard isUncertain || problem(forConnection: connection) == nil else { return }
        await askService(about: connection, modelContext: modelContext)
    }

    /// Only an answer about the key that is there now counts.
    private func askService(about connection: UUID, modelContext: ModelContext) async {
        let answer = await actions.askConnection(connection, modelContext)
        guard !Task.isCancelled, let needsKey = answer.needsKey else { return }
        serviceAnswered(connection, takesKey: !needsKey, slot: slot(of: connection, in: modelContext))
    }

    /// A refused key that is perhaps another one now. Its problem stays, and
    /// the service is asked once: it is the only one that knows.
    private func askAboutUncertainKeys(of items: [CapabilityAttentionProbe.Item]) {
        guard let modelContext else { return }
        for account in items.flatMap(\.connections).map(\.account) {
            guard let slot = account.credentialNamespaceID,
                  keyRecords[account.id]?.isUncertain(about: slot) == true,
                  askedSlots.insert(slot).inserted else { continue }
            Task { [weak self] in await self?.askService(about: account.id, modelContext: modelContext) }
        }
    }
}
