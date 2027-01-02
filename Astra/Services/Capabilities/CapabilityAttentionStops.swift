import Foundation
import Observation
import SwiftData
import ASTRACore
import ASTRAModels

/// The tasks that stopped because of a capability, for every window.
///
/// The status of such a task is only "failed". Why it failed is in its newest
/// request, and the store is read for that away from the main actor: one query
/// for all tasks, and only when a failed task is new or has changed.
@MainActor
@Observable
final class CapabilityStops {
    /// By `task.persistentModelID`.
    private(set) var byTask: [PersistentIdentifier: CapabilityStop] = [:]

    @ObservationIgnored private var answered: [PersistentIdentifier: CapabilityStopReader.Candidate] = [:]
    @ObservationIgnored private var reading: Task<Void, Never>?
    @ObservationIgnored private var wanted: [CapabilityStopReader.Candidate] = []
    @ObservationIgnored private var works: [String: Works] = [:]
    /// Tasks without an answer after all attempts, for example because an old
    /// request never ended. They wait before they are read again.
    @ObservationIgnored private var unanswered: [CapabilityStopReader.Candidate: Date] = [:]
    /// Called with the stops that were not known before.
    @ObservationIgnored var onNewStops: ([CapabilityStop]) -> Void = { _ in }

    /// How often and how long this waits for a task whose state is not saved yet.
    private let attempts: Int
    private let pause: Duration
    private static let unansweredPause: TimeInterval = 60

    /// When something was seen to work, by `CapabilityProblem.repairID`.
    struct Works: Equatable {
        var checkedAt: Date
        var key: Key?

        /// That a key is there does not say that the service takes it.
        struct Key: Equatable {
            /// `CapabilityStopPayload.Item.keySlot`, as it is now.
            var slot: UUID?
            /// When the service took it.
            var acceptedAt: Date?
            /// When it was saved in a notice, and nobody could check it.
            var savedAt: Date?
        }
    }

    init(attempts: Int = 5, pause: Duration = .milliseconds(400)) {
        self.attempts = attempts
        self.pause = pause
    }

    subscript(task: AgentTask) -> CapabilityStop? { byTask[task.persistentModelID] }

    /// `candidates` are all tasks that failed, are not closed and have no
    /// message under way. A task that is not one of them any more is forgotten
    /// at once: the person resumed it, answered it or closed it.
    func update(candidates: [CapabilityStopReader.Candidate], container: ModelContainer) {
        let owners = Set(candidates.map(\.owner))
        let left = byTask.filter { owners.contains($0.key) }
        if left.count != byTask.count { byTask = left }
        answered = answered.filter { owners.contains($0.key) }

        // The old answer of a task that changed stays until the new one is
        // here: a new title must not take its mark away for a moment.
        let now = Date()
        unanswered = unanswered.filter { now.timeIntervalSince($0.value) < Self.unansweredPause }
        let open = candidates.filter { answered[$0.owner] != $0 && unanswered[$0] == nil }
        guard open != wanted else { return }
        reading?.cancel()
        wanted = open
        guard !open.isEmpty else { return reading = nil }
        reading = Task { [weak self, attempts, pause] in
            var open = open
            for attempt in 0..<attempts where !open.isEmpty {
                if attempt > 0 { try? await Task.sleep(for: pause) }
                guard !Task.isCancelled else { return }
                let answers = await CapabilityStopReader.answers(to: open, container: container)
                guard !Task.isCancelled, let self else { return }
                self.take(answers)
                open.removeAll { answers[$0] != nil }
            }
            self?.gaveUp(on: open)
        }
    }

    /// What the last check saw. The tasks that waited for it can be resumed,
    /// and still wait: only the person resumes them.
    func note(working: [String: Works], broken: Set<String>) {
        works.merge(working) { $1 }
        broken.forEach { works[$0] = nil }
        let marked = byTask.mapValues(withRepairs)
        if marked != byTask { byTask = marked }
    }

    /// For tests: returns when nothing is read any more.
    func waitUntilRead() async { await reading?.value }

    private func take(_ answers: [CapabilityStopReader.Candidate: CapabilityStop?]) {
        var stops = byTask
        var new: [CapabilityStop] = []
        for (candidate, stop) in answers {
            answered[candidate.owner] = candidate
            let stop = stop.map(withRepairs)
            if let stop, stops[candidate.owner]?.runID != stop.runID || stops[candidate.owner] == nil { new.append(stop) }
            stops[candidate.owner] = stop
        }
        if stops != byTask { byTask = stops }
        if !new.isEmpty { onNewStops(new) }
    }

    private func gaveUp(on open: [CapabilityStopReader.Candidate]) {
        wanted = []
        for candidate in open { unanswered[candidate] = Date() }
    }

    private func withRepairs(_ stop: CapabilityStop) -> CapabilityStop {
        var stop = stop
        let outcomes = stop.repairs.map { outcome(of: $0, need: $1, for: stop) }
        stop.isRepaired = !outcomes.isEmpty && outcomes.allSatisfy { $0 == .works }
        stop.hasNewKey = !outcomes.isEmpty && !stop.isRepaired && !outcomes.contains(.broken)
        return stop
    }

    private enum Outcome { case broken, newKey, works }

    private func outcome(of repairID: String, need: CapabilityNeed, for stop: CapabilityStop) -> Outcome {
        guard let works = works[repairID] else { return .broken }
        guard need == .key else { return works.checkedAt > stop.date ? .works : .broken }
        guard let key = works.key else { return .broken }
        let refused = stop.items.first { $0.repairID == repairID }?.keySlot
        // Without the place of the refused key only a save that was seen says
        // that this is another one.
        let isNew = (refused != nil && refused != key.slot) || (key.savedAt ?? .distantPast) > stop.date
        if let acceptedAt = key.acceptedAt, isNew || acceptedAt > stop.date { return .works }
        return isNew ? .newKey : .broken
    }
}

/// Reads the newest request of failed tasks, and for the ones that stopped for
/// a capability the few events that say which.
enum CapabilityStopReader {
    /// A task as the main context has it. A fresh context sees only what is
    /// saved, so an answer counts only when both agree on the date.
    struct Candidate: Hashable, Sendable {
        let owner: PersistentIdentifier
        let taskID: UUID
        let workspaceID: UUID?
        let updatedAt: Date
        /// Imported copies have the same `taskID`. The request says which one
        /// it belongs to, and only then that has to be read.
        var isShared = false
    }

    static func answers(to candidates: [Candidate], container: ModelContainer) async -> [Candidate: CapabilityStop?] {
        let read = Task.detached(priority: .utility) {
            let context = ModelContext(container)
            context.autosaveEnabled = false
            do {
                return try stops(of: candidates, in: context)
            } catch {
                AppLogger.warning(
                    "Why tasks stopped could not be read: \(error.localizedDescription)", category: "UI")
                return [:]
            }
        }
        return await withTaskCancellationHandler { await read.value } onCancel: { read.cancel() }
    }

    /// No entry for a task whose newest state is not in the store yet.
    static func stops(of candidates: [Candidate], in context: ModelContext) throws -> [Candidate: CapabilityStop?] {
        let taskIDs = Set(candidates.map(\.taskID))
        let saved = try savedDates(of: taskIDs, in: context)
        let requests = try newestFirst(of: taskIDs, in: context)
        var answers: [Candidate: CapabilityStop?] = [:]
        for candidate in candidates where saved[candidate.owner] == candidate.updatedAt {
            guard !Task.isCancelled else { break }
            guard let newest = newest(of: candidate, among: requests[candidate.taskID] ?? []) else {
                // It ran before requests were recorded. Nothing tells why it failed.
                answers.updateValue(nil, forKey: candidate)
                continue
            }
            guard newest.state.isTerminal else { continue }
            guard let reason = newest.terminalReason.flatMap(CapabilityStopReason.init(rawValue:)) else {
                answers.updateValue(nil, forKey: candidate)
                continue
            }
            answers.updateValue(try stop(of: candidate, request: newest, reason: reason, in: context), forKey: candidate)
        }
        return answers
    }

    /// `updatedAt` of the tasks as they are in the store.
    private static func savedDates(
        of taskIDs: Set<UUID>, in context: ModelContext
    ) throws -> [PersistentIdentifier: Date] {
        var dates: [PersistentIdentifier: Date] = [:]
        try inPieces(taskIDs) { piece in
            var query = FetchDescriptor<AgentTask>(predicate: #Predicate { piece.contains($0.id) })
            query.propertiesToFetch = [\.id, \.updatedAt]
            for task in try context.fetch(query) { dates[task.persistentModelID] = task.updatedAt }
        }
        return dates
    }

    /// One query for all tasks, and not one for each.
    private static func newestFirst(of taskIDs: Set<UUID>, in context: ModelContext) throws -> [UUID: [TaskTurnRequest]] {
        var found: [UUID: [TaskTurnRequest]] = [:]
        try inPieces(taskIDs) { piece in
            var query = FetchDescriptor<TaskTurnRequest>(
                predicate: #Predicate { piece.contains($0.taskID) },
                sortBy: [SortDescriptor(\.sequence, order: .reverse)]
            )
            // Without the saved launch policy, which is most of the row.
            query.propertiesToFetch = [
                \.taskID, \.runID, \.sequence, \.stateRawValue, \.terminalReason, \.terminalAt, \.submittedAt
            ]
            for request in try context.fetch(query) { found[request.taskID, default: []].append(request) }
        }
        return found
    }

    /// The store takes only so many IDs in one query.
    private static func inPieces(_ taskIDs: Set<UUID>, _ read: ([UUID]) throws -> Void) rethrows {
        let ids = Array(taskIDs)
        let size = TaskTurnRequestOwnership.candidateLookupBatch
        for start in stride(from: 0, to: ids.count, by: size) {
            try read(Array(ids[start..<min(start + size, ids.count)]))
        }
    }

    private static func newest(of candidate: Candidate, among requests: [TaskTurnRequest]) -> TaskTurnRequest? {
        guard candidate.isShared else { return requests.first }
        let owner = StoredModelID(candidate.owner)
        return requests.first { TaskTurnOwnerBinding(json: $0.executionPolicySnapshotJSON) == .owner(owner) }
    }

    private static func stop(
        of candidate: Candidate, request: TaskTurnRequest, reason: CapabilityStopReason, in context: ModelContext
    ) throws -> CapabilityStop {
        var stop = CapabilityStop(
            reason: reason, runID: request.runID,
            date: request.terminalAt ?? request.submittedAt, workspaceID: candidate.workspaceID)
        guard let runID = request.runID else { return stop }
        stop.events = try events(of: candidate.owner, in: context).filter { $0.runID == runID }
        if let recorded = stop.events.last(where: { $0.type == TaskEventTypes.System.runtimeLaunchBlocked.rawValue }) {
            stop.items = CapabilityStopPayload.decode(from: recorded.payload)?.capabilities ?? []
        }
        if reason == .sessionExpired {
            let captured = stop.events.last { $0.type == TaskEventTypes.System.runtimeRepairContext.rawValue }
                .flatMap { RuntimeRepairContext.decode(from: $0.payload) }
            stop.repair = TaskRunStopEvidence.repair(events: stop.events, runID: runID)
            stop.needsManualSetup = captured?.offersAction == false || stop.repair?.executionCommand == nil
        }
        return stop
    }

    private static let eventTypes = [
        TaskEventTypes.System.runtimeLaunchBlocked.rawValue,
        TaskEventTypes.System.runtimeRepairContext.rawValue,
        TaskEventTypes.System.runtimeRepairRequired.rawValue
    ]
    private static let eventLimit = 8

    private static func events(of owner: PersistentIdentifier, in context: ModelContext) throws -> [TaskEventSnapshot] {
        let types = eventTypes
        var query = FetchDescriptor<TaskEvent>(
            predicate: TaskOwnerPredicate.pick(
                for: owner,
                in: context,
                indexed: TaskOwnerPredicate.events(ownedBy: owner, types: types),
                portable: #Predicate<TaskEvent> { $0.task?.persistentModelID == owner && types.contains($0.type) }
            ),
            sortBy: [SortDescriptor(\.timestamp, order: .reverse)]
        )
        query.fetchLimit = eventLimit
        return try context.fetch(query).reversed().map(TaskEventSnapshot.init(event:))
    }
}
