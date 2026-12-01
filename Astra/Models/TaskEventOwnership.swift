import Foundation
import SwiftData
import os

/// A task does not list its events (schema V22); an event points at its task
/// and nothing points back. Storing the list cost a reload of the task's whole
/// history on every event inserted after a save: 0.8 to 0.9 s on a task with
/// 77,000 events, twelve or more times a turn.
///
/// The list also gave three rules for free. This type is their one owner, and
/// it applies them when a model context is about to save:
///
/// - Events die with their task. That covers a task deleted because its
///   workspace was. An event left behind is not harmless: reading its `task`
///   is a fatal error.
/// - A task that was inserted and deleted again before a save takes its
///   unsaved events with it. Otherwise the save would store a blank task
///   again through the event that still points at it, and fail.
/// - Events attached to a task that had no model context yet are stored with
///   the task.
///
/// The observer is process-wide and is added the first time the schema, a
/// task or an event is made, so there is no store it does not cover.
public enum TaskEventOwnership {
    /// Idempotent and cheap. Called wherever a store, a task or an event comes
    /// into being.
    public static func activate() {
        _ = observer
    }

    private static let observer: NSObjectProtocol = NotificationCenter.default.addObserver(
        forName: ModelContext.willSave, object: nil, queue: nil
    ) { note in
        guard let context = note.object as? ModelContext else { return }
        settle(context)
    }

    private static let log = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "com.coral.ASTRA", category: "Persistence"
    )

    /// Applies the three rules to `context`'s pending changes. A save calls it
    /// through the observer. It is idempotent, so code that must see the
    /// pending changes exactly as the save will write them can call it first.
    public static func settle(_ context: ModelContext) {
        for model in context.insertedModelsArray {
            if let task = model as? AgentTask, !task.isDeleted {
                storeDetachedEvents(of: task, in: context)
            }
        }
        // Read again: the step above may have inserted events.
        for model in context.insertedModelsArray {
            guard let event = model as? TaskEvent, let owner = event.task else { continue }
            if owner.isDeleted || owner.modelContext == nil { context.delete(event) }
        }
        for model in context.deletedModelsArray {
            guard let task = model as? AgentTask else { continue }
            for event in storedEvents(of: task, in: context) where !event.isDeleted {
                context.delete(event)
            }
        }
    }

    /// Inserts the events attached to `task` while it had no model context.
    /// Reads call it too, so they see those events before the first save.
    static func storeDetachedEvents(of task: AgentTask, in context: ModelContext) {
        guard !task.detachedEvents.isEmpty else { return }
        let events = task.detachedEvents
        task.detachedEvents = []
        for event in events where event.modelContext == nil {
            if event.task !== task { event.task = task }
            context.insert(event)
        }
    }

    // MARK: - Reading the whole history

    /// Every event of `task`: what the store holds for it, changed by what
    /// `context` has not saved yet.
    ///
    /// The stored rows are kept on the task between reads and checked against
    /// the store every time, by identifier and without this context's pending
    /// changes, so the order is the store's and nothing has to tell the task
    /// that a row came or went: on a task with 77,000 events the check takes
    /// about 6 ms and reading the rows again takes 530 ms. A few rows the
    /// store has gained since the last read are added by identifier; anything
    /// else (a row gone from the middle, many new rows, a first read) fetches
    /// them all.
    ///
    /// Order: stored rows as the store returns them, then unsaved events by
    /// time. The stored list never promised an order; sort where it matters.
    static func history(of task: AgentTask, in context: ModelContext) -> [TaskEvent] {
        storeDetachedEvents(of: task, in: context)
        let owner = task.persistentModelID
        guard var events = storedRows(of: task, owner: owner, in: context) else {
            return storedEvents(of: task, in: context).filter { !$0.isDeleted && $0.task?.persistentModelID == owner }
        }
        guard context.hasChanges else { return events }

        var gone = Set<ObjectIdentifier>()
        var edited: [TaskEvent] = []
        var unsaved: [TaskEvent] = []
        for model in context.deletedModelsArray {
            if let event = model as? TaskEvent { gone.insert(ObjectIdentifier(event)) }
        }
        for model in context.changedModelsArray {
            guard let event = model as? TaskEvent, !event.isDeleted else { continue }
            if event.task?.persistentModelID == owner {
                edited.append(event)
            } else {
                gone.insert(ObjectIdentifier(event))
            }
        }
        for model in context.insertedModelsArray {
            guard let event = model as? TaskEvent, !event.isDeleted,
                  event.task?.persistentModelID == owner else { continue }
            unsaved.append(event)
        }
        if !gone.isEmpty { events.removeAll { gone.contains(ObjectIdentifier($0)) } }
        if !edited.isEmpty {
            // An edited row of this task is usually one the store already
            // lists; it is new here only if it was moved in from another task.
            let listed = Set(events.map(ObjectIdentifier.init))
            events.append(contentsOf: edited.filter { !listed.contains(ObjectIdentifier($0)) })
        }
        if unsaved.count > 1 {
            // By time, read once per event; the id only settles a tie.
            let timed = unsaved.map { (time: $0.timestamp, event: $0) }.sorted {
                $0.time != $1.time ? $0.time < $1.time : $0.event.id.uuidString < $1.event.id.uuidString
            }
            unsaved = timed.map(\.event)
        }
        events.append(contentsOf: unsaved)
        return events
    }

    /// The stored rows of `owner`, in the store's order, or nil when the store
    /// could not be asked.
    private static func storedRows(
        of task: AgentTask,
        owner: PersistentIdentifier,
        in context: ModelContext
    ) -> [TaskEvent]? {
        var descriptor = FetchDescriptor<TaskEvent>(predicate: TaskOwnerPredicate.pick(
            for: owner, in: context,
            indexed: TaskOwnerPredicate.events(ownedBy: owner),
            portable: #Predicate<TaskEvent> { $0.task?.persistentModelID == owner }
        ))
        descriptor.includePendingChanges = false
        guard let ids = try? context.fetchIdentifiers(descriptor) else { return nil }

        let kept: TaskStoredHistory
        if let existing = task.storedHistory {
            kept = existing
        } else {
            kept = TaskStoredHistory()
            task.storedHistory = kept
        }
        if ids == kept.ids { return kept.events }

        var common = 0
        let limit = min(ids.count, kept.ids.count)
        while common < limit, ids[common] == kept.ids[common] { common += 1 }
        if ids.count - common <= resolvedOneByOne {
            var events = Array(kept.events.prefix(common))
            events.reserveCapacity(ids.count)
            for id in ids[common...] {
                // The context does not keep a saved row alive, so the event it
                // stored a moment ago is usually no longer registered and
                // comes back here as a fault: one small read when it is used.
                guard let event = context.model(for: id) as? TaskEvent else { break }
                events.append(event)
            }
            if events.count == ids.count {
                kept.events = events
                kept.ids = ids
                return events
            }
        }
        descriptor.relationshipKeyPathsForPrefetching = [\TaskEvent.run]
        guard let rows = try? context.fetch(descriptor) else { return nil }
        kept.events = rows
        kept.ids = rows.map(\.persistentModelID)
        return rows
    }

    /// A row added by identifier is read from the store on its own when it
    /// is first used; above this many, one fetch for all rows is cheaper.
    private static let resolvedOneByOne = 64

    /// Every event row of `task` in `context` that matches a narrower rule,
    /// pending inserts included and pending deletes left out. An empty answer
    /// after a failed fetch is logged: there is no second copy of the history
    /// to fall back on.
    static func storedEvents(
        of task: AgentTask,
        in context: ModelContext,
        indexed: Predicate<TaskEvent>? = nil,
        portable: Predicate<TaskEvent>? = nil
    ) -> [TaskEvent] {
        let owner = task.persistentModelID
        let taskID = task.id
        let indexed = indexed ?? TaskOwnerPredicate.events(ownedBy: owner)
        // By owner, never by the task's UUID alone: an imported copy can share
        // the UUID, and the deletion rule must not reach its rows.
        let portable = portable ?? #Predicate<TaskEvent> { $0.task?.persistentModelID == owner }
        let picked = TaskOwnerPredicate.pick(for: owner, in: context, indexed: indexed, portable: portable)
        var descriptor = FetchDescriptor(predicate: picked)
        descriptor.relationshipKeyPathsForPrefetching = [\TaskEvent.run]
        do {
            return try context.fetch(descriptor)
        } catch {
            log.error("task_events_read_failed task=\(taskID.uuidString, privacy: .public) error=\(error.localizedDescription, privacy: .public)")
            return []
        }
    }
}

/// A task's stored event rows as last read, with the identifiers the store
/// returned for them. `TaskEventOwnership.history` owns it and checks it
/// against the store before every use; nothing else reads or writes it.
final class TaskStoredHistory {
    var ids: [PersistentIdentifier] = []
    var events: [TaskEvent] = []
}
