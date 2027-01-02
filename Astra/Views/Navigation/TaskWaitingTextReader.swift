import Foundation
import Observation
import SwiftData
import SwiftUI
import ASTRAModels

/// The sentences of `TaskWaitingText` for the tasks that wait, for the board and
/// for the list of all tasks.
///
/// A view that shows them owns one of these and adds `refreshing(_:for:in:)`.
@MainActor
@Observable
final class TaskWaitingTexts {
    /// By `task.persistentModelID`. A task without a sentence has no entry.
    private(set) var texts: [PersistentIdentifier: String] = [:]

    @ObservationIgnored private var answered: Set<TaskWaitingTextReader.Request> = []
    @ObservationIgnored private var generation = 0

    /// How often and how long this waits for a task whose state is not saved yet.
    private let attempts: Int
    private let pause: Duration

    init(attempts: Int = 5, pause: Duration = .seconds(1)) {
        self.attempts = attempts
        self.pause = pause
    }

    /// Reads only the tasks that are new or have changed. Until their answer
    /// arrives they have no sentence, because the old one can be wrong.
    func refresh(for tasks: [AgentTask], in context: ModelContext) async {
        generation += 1
        let current = generation
        let requests = TaskWaitingTextReader.requests(for: tasks)
        answered.formIntersection(requests)
        let known = Set(answered.map(\.owner))
        show(texts.filter { known.contains($0.key) })

        var open = requests.filter { !answered.contains($0) }
        for attempt in 0..<attempts where !open.isEmpty {
            if attempt > 0 { try? await Task.sleep(for: pause) }
            guard !Task.isCancelled, generation == current else { return }
            let answers = await TaskWaitingTextReader.answers(to: open, container: context.container)
            guard !Task.isCancelled, generation == current else { return }
            var texts = texts
            for (request, sentence) in answers {
                texts[request.owner] = sentence
                answered.insert(request)
            }
            show(texts)
            open.removeAll { answers[$0] != nil }
        }
    }

    private func show(_ texts: [PersistentIdentifier: String]) {
        if self.texts != texts { self.texts = texts }
    }
}

extension View {
    /// Keeps `texts` up to date. `tasks` may hold tasks that do not wait.
    func refreshing(_ texts: TaskWaitingTexts, for tasks: [AgentTask], in context: ModelContext) -> some View {
        task(id: TaskWaitingTextReader.requests(for: tasks)) {
            await texts.refresh(for: tasks, in: context)
        }
    }
}

/// Reads the last run of the tasks that wait, and the few events that explain
/// why it stopped, away from the main actor.
enum TaskWaitingTextReader {
    /// A task as the main context has it. A fresh context sees only what is
    /// saved, so an answer counts only when both agree on these values.
    struct Request: Hashable, Sendable {
        let owner: PersistentIdentifier
        let updatedAt: Date
        let openPermissions: String?
    }

    @MainActor
    static func requests(for tasks: [AgentTask]) -> [Request] {
        tasks.compactMap { task in
            guard task.isLive, task.status == .pendingUser, !task.isDone else { return nil }
            return Request(
                owner: task.persistentModelID,
                updatedAt: task.updatedAt,
                openPermissions: task.runtimePermissionOpenRequestsJSON
            )
        }
    }

    /// One entry for each request that the store could answer. The value is nil
    /// when there is nothing certain to say.
    static func answers(to requests: [Request], container: ModelContainer) async -> [Request: String?] {
        let read = Task.detached(priority: .utility) {
            let context = ModelContext(container)
            context.autosaveEnabled = false
            var answers: [Request: String?] = [:]
            for request in requests {
                guard !Task.isCancelled else { break }
                do {
                    guard let evidence = try findEvidence(for: request, in: context) else { continue }
                    answers.updateValue(TaskWaitingText.sentence(for: evidence), forKey: request)
                } catch {
                    AppLogger.warning(
                        "What a task waits for could not be read: \(error.localizedDescription)", category: "UI"
                    )
                }
            }
            return answers
        }
        return await withTaskCancellationHandler { await read.value } onCancel: { read.cancel() }
    }

    /// Nil while the store does not have the state that the request is about.
    static func findEvidence(for request: Request, in context: ModelContext) throws -> TaskWaitingText.Evidence? {
        let owner = request.owner
        var taskQuery = FetchDescriptor<AgentTask>(predicate: #Predicate { $0.persistentModelID == owner })
        taskQuery.fetchLimit = 1
        guard let task = try context.fetch(taskQuery).first,
              task.status == .pendingUser, !task.isDone,
              task.updatedAt == request.updatedAt,
              task.runtimePermissionOpenRequestsJSON == request.openPermissions else { return nil }

        var evidence = TaskWaitingText.Evidence()
        evidence.permissionRequest = TaskRuntimePermissionOpenRequestStore.latestRequestPayload(for: task)
        guard evidence.permissionRequest == nil, let run = try lastRun(of: owner, in: context) else { return evidence }

        let events = try stopEvents(of: owner, in: context)
        evidence.stopReason = run.typedStopReason
        evidence.launchBlock = TaskRunStopEvidence.launchBlock(events: events, runID: run.id)
        evidence.isCredentialQuestionOpen = TaskRunStopEvidence.containerCredentialQuestion(events: events, runID: run.id) != nil
        evidence.publication = publication(events.filter { $0.runID == run.id })
        evidence.isDismissed = isDismissed(run, events: events)
        return evidence
    }

    private static func lastRun(of owner: PersistentIdentifier, in context: ModelContext) throws -> TaskRun? {
        var query = FetchDescriptor<TaskRun>(
            predicate: TaskOwnerPredicate.pick(
                for: owner,
                in: context,
                indexed: TaskOwnerPredicate.runs(ownedBy: owner),
                portable: #Predicate<TaskRun> { $0.task?.persistentModelID == owner }
            ),
            sortBy: [SortDescriptor(\.startedAt, order: .reverse)]
        )
        query.fetchLimit = 1
        query.propertiesToFetch = [\.id, \.startedAt, \.stopReason]
        return try context.fetch(query).first
    }

    private static let eventTypes = [
        dismissedEventType,
        TaskEventTypes.System.runtimeLaunchBlocked.rawValue,
        ContainerCredentialTrustEvent.eventType.rawValue,
        TaskExternalOutcomeEventTypes.publicationRequested,
        TaskExternalOutcomeEventTypes.publicationReceipt
    ]
    private static let dismissedEventType = TaskEventTypes.Task.dismissed.rawValue
    private static let eventLimit = 32

    /// Oldest first. A task has a few events of these types, and only the last
    /// ones can be about its last run.
    private static func stopEvents(of owner: PersistentIdentifier, in context: ModelContext) throws -> [TaskEventSnapshot] {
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

    private static func publication(_ events: [TaskEventSnapshot]) -> TaskWaitingText.Publication {
        guard let request = events.last(where: { $0.type == TaskExternalOutcomeEventTypes.publicationRequested }) else {
            return .notRequested
        }
        let hasReceipt = events.contains {
            $0.type == TaskExternalOutcomeEventTypes.publicationReceipt && $0.timestamp >= request.timestamp
        }
        return hasReceipt ? .published : .pending
    }

    /// An old dismissal has no run of its own and is about the runs before it.
    private static func isDismissed(_ run: TaskRun, events: [TaskEventSnapshot]) -> Bool {
        events.contains {
            $0.type == dismissedEventType && ($0.runID == run.id || ($0.runID == nil && $0.timestamp >= run.startedAt))
        }
    }
}
