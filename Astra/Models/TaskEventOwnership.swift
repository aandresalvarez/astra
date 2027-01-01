import Foundation
import SwiftData
import os

/// A task does not list its events (schema V22); an event points at its task
/// and nothing points back. Storing the list cost a reload of the task's whole
/// history on every event inserted after a save: 0.8 to 0.9 s on a task with
/// 77,000 events, twelve or more times a turn.
///
/// The list also gave three rules for free. This type is their one owner.
/// Code that deletes a task or a workspace does it through `delete(_:in:)`,
/// which removes the events first. Every rule is applied again when a model
/// context is about to save, for deletions that came another way (a test, a
/// cascade nobody listed) and for the two rules no call site owns:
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
/// task or an event is made, so there is no store it does not cover. It is a
/// second line, not the only one: `ModelContext.willSave` has not been posted
/// reliably on every system ASTRA supports.
public enum TaskEventOwnership {
    /// Idempotent and cheap. Called wherever a store, a task or an event comes
    /// into being.
    public static func activate() {
        _ = observer
        _ = saveObserver
    }

    /// Counts saves of every model context in the process. Where a check of
    /// the stored rows would scan the event table (before macOS 27), a kept
    /// list is trusted while no save has happened since it was read.
    private static let saveObserver: NSObjectProtocol = NotificationCenter.default.addObserver(
        forName: ModelContext.didSave, object: nil, queue: nil
    ) { note in
        saves.withLock { $0.count &+= 1; $0.observed = true }
        if let context = note.object as? ModelContext { committed(context) }
    }

    private static let saves = OSAllocatedUnfairLock(initialState: (count: UInt64(0), observed: false))

    /// The number of model-context saves in the process, or nil until the
    /// observer has seen one (before that, a save may have gone uncounted).
    /// Rows read from the store while the count stood at a value are still
    /// the store's rows while it stands there. Read it before asking the
    /// store, so a save that lands during the read makes the next one ask.
    static var observedSaveCount: UInt64? {
        let saved = saves.withLock { $0 }
        return saved.observed ? saved.count : nil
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

    // MARK: - Deleting

    /// Deletes `task` and, before it, every event of it that `context` holds,
    /// saved or not. Both deletions are pending changes of the same save, so
    /// a failed save or a rollback keeps the task with its history.
    ///
    /// Returns false, and deletes nothing, when the task's events cannot be
    /// read: deleting the task without them would leave rows whose owner is
    /// gone, and reading that owner is a fatal error. The task stays as it
    /// was, so the deletion can be tried again.
    @discardableResult
    public static func delete(_ task: AgentTask, in context: ModelContext) -> Bool {
        guard let events = eventsToDelete(of: task, in: context) else { return false }
        for event in events where !event.isDeleted { context.delete(event) }
        task.storedHistory = nil
        context.delete(task)
        return true
    }

    /// Deletes `workspace`, whose tasks SwiftData deletes with it, and before
    /// it the events of each of those tasks. Returns false, and deletes
    /// nothing, when any of those tasks' events cannot be read.
    @discardableResult
    public static func delete(_ workspace: Workspace, in context: ModelContext) -> Bool {
        var events: [TaskEvent] = []
        for task in workspace.tasks {
            guard let rows = eventsToDelete(of: task, in: context) else { return false }
            events += rows
        }
        for event in events where !event.isDeleted { context.delete(event) }
        for task in workspace.tasks { task.storedHistory = nil }
        context.delete(workspace)
        return true
    }

    /// The error the throwing forms raise when a deletion was refused.
    public struct EventsUnreadable: LocalizedError {
        public init() {}
        public var errorDescription: String? { "The task's history could not be read, so it was not deleted." }
    }

    /// `delete(_:in:)` for a task, throwing `EventsUnreadable` when nothing
    /// was deleted, for a deletion step that must stop its workflow.
    public static func deleteOrThrow(_ task: AgentTask, in context: ModelContext) throws {
        guard delete(task, in: context) else { throw EventsUnreadable() }
    }

    /// `delete(_:in:)` for a workspace, throwing when nothing was deleted.
    public static func deleteOrThrow(_ workspace: Workspace, in context: ModelContext) throws {
        guard delete(workspace, in: context) else { throw EventsUnreadable() }
    }

    /// Every event of `task` in `context`, saved or not, or nil when the store
    /// cannot be read. Tries the indexed predicate, then the portable one.
    /// Detached events need no deleting: they are stored only with a task
    /// that is not deleted, and a rollback of the deletion keeps them.
    private static func eventsToDelete(of task: AgentTask, in context: ModelContext) -> [TaskEvent]? {
        let owner = task.persistentModelID
        // Rows only: no run prefetch, nothing here reads them.
        let indexed = FetchDescriptor(predicate: TaskOwnerPredicate.events(ownedBy: owner))
        let portable = FetchDescriptor<TaskEvent>(predicate: #Predicate { $0.task?.persistentModelID == owner })
        let preferred = TaskOwnerPredicate.usesRelationshipIndex(for: owner, in: context)
        for descriptor in preferred ? [indexed, portable] : [portable] {
            if let rows = try? context.fetch(descriptor) { return rows }
        }
        log.fault("task_events_delete_failed task=\(task.id.uuidString, privacy: .public)")
        return nil
    }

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
        // Deletions that did not go through `delete(_:in:)`. A notification
        // cannot stop the save, so if the events cannot be read here they
        // stay behind; that failure is logged as a fault.
        let deleted = context.deletedModelsArray
        let tasks = deleted.compactMap { $0 as? AgentTask }
        guard !tasks.isEmpty else { return }
        let gone = Set(deleted.lazy.compactMap { ($0 as? TaskEvent)?.persistentModelID })
        let movedIn = Set(context.changedModelsArray.lazy.compactMap { ($0 as? TaskEvent)?.task?.persistentModelID })
        for task in tasks where movedIn.contains(task.persistentModelID) || !hasOnlyDeletedEvents(task, gone, in: context) {
            guard let events = eventsToDelete(of: task, in: context) else { continue }
            for event in events where !event.isDeleted { context.delete(event) }
        }
    }

    /// Whether every event the store has for `task` is in `gone`, the events
    /// this context is about to delete. `delete(_:in:)` leaves it that way.
    ///
    /// Asked first because a plain fetch goes through all the pending changes:
    /// for a workspace with 600 tasks and 36,000 events, one fetch per task
    /// held the main thread for 17 s. The identifiers of the stored rows do
    /// not, and they make no objects.
    private static func hasOnlyDeletedEvents(
        _ task: AgentTask, _ gone: Set<PersistentIdentifier>, in context: ModelContext
    ) -> Bool {
        let owner = task.persistentModelID
        var descriptor = FetchDescriptor<TaskEvent>(
            predicate: TaskOwnerPredicate.usesRelationshipIndex(for: owner, in: context)
                ? TaskOwnerPredicate.events(ownedBy: owner)
                : #Predicate<TaskEvent> { $0.task?.persistentModelID == owner }
        )
        descriptor.includePendingChanges = false
        guard let stored = try? context.fetchIdentifiers(descriptor) else { return false }
        return stored.allSatisfy(gone.contains)
    }

    /// Inserts the events attached to `task` while it had no model context.
    /// Reads call it too, so they see those events before the first save.
    ///
    /// The list itself is kept until a save of `context` commits them: if
    /// that save fails and the caller rolls back, SwiftData forgets the
    /// inserts, and the list is the only copy left to insert again.
    public static func storeDetachedEvents(of task: AgentTask, in context: ModelContext) {
        guard !task.detachedEvents.isEmpty else { return }
        var pending = false
        for event in task.ownedDetachedEvents {
            if event.modelContext == nil {
                context.insert(event)
                pending = true
            } else if event.modelContext === context {
                // Inserted already, by this read or by the caller: the list
                // is still cleared when this context saves them.
                pending = true
            }
        }
        guard pending else { return }
        let id = ObjectIdentifier(context)
        stagedDetached.withLock { entries in
            guard !entries.contains(where: { $0.context == id && $0.task.task === task }) else { return }
            entries.append((id, WeakTask(task: task)))
        }
    }

    /// Tasks whose detached events were inserted into a context that has not
    /// saved them yet, cleared when that context saves.
    private static let stagedDetached = OSAllocatedUnfairLock<[(context: ObjectIdentifier, task: WeakTask)]>(initialState: [])

    private static func committed(_ context: ModelContext) {
        let id = ObjectIdentifier(context)
        let tasks = stagedDetached.withLock { entries -> [AgentTask] in
            let mine = entries.filter { $0.context == id }.compactMap(\.task.task)
            entries.removeAll { $0.context == id || $0.task.task == nil }
            return mine
        }
        // Saved with the task: the store holds them now. A task the context
        // no longer has (rolled back) keeps its list for the next insert.
        for task in tasks where task.modelContext === context { task.detachedEvents = [] }
    }

    // MARK: - Reading the whole history

    /// Every event of `task`: what the store holds for it, changed by what
    /// `context` has not saved yet.
    ///
    /// The stored rows are kept on the task between reads and checked against
    /// the store every time, by identifier and without this context's pending
    /// changes, so the order is the store's and nothing has to tell the task
    /// that a row came or went: on a task with 77,000 events the check takes
    /// about 6 ms and reading the rows again takes 530 ms. (Where SwiftData
    /// cannot use the relationship's index, before macOS 27, that check would
    /// scan the event table, so there the kept rows are trusted while no model
    /// context has saved since they were checked.) A few rows the
    /// store has gained since the last read are added by identifier; anything
    /// else (a row gone from the middle, many new rows, a first read) fetches
    /// them all.
    ///
    /// Order: stored rows as the store returns them, then unsaved events as
    /// they were made. The stored list never promised an order; sort where it
    /// matters.
    static func history(of task: AgentTask, in context: ModelContext) -> [TaskEvent] {
        if let events = try? checkedHistory(of: task, in: context) { return events }
        // The store cannot be read at all. The rows last read are a better
        // answer than none: an empty history reads as "nothing happened
        // yet" to every rule that checks for an event before acting.
        log.error("task_events_read_failed task=\(task.id.uuidString, privacy: .public) fallback=kept_rows")
        let kept = task.storedHistory?.events.filter { $0.modelContext != nil && !$0.isDeleted } ?? []
        return withPendingChanges(kept, owner: task.persistentModelID, in: context)
    }

    /// `history(of:in:)`, throwing when the store cannot be read instead of
    /// answering the rows last read, for a copy that must know its history
    /// is complete (a launch copy).
    public static func checkedHistory(of task: AgentTask, in context: ModelContext) throws -> [TaskEvent] {
        storeDetachedEvents(of: task, in: context)
        let owner = task.persistentModelID
        if let rows = storedRows(of: task, owner: owner, in: context) {
            return withPendingChanges(rows, owner: owner, in: context)
        }
        return try checkedStoredEvents(of: task, in: context)
            .filter { !$0.isDeleted && $0.task?.persistentModelID == owner }
    }

    /// Stored rows changed by what `context` has not saved yet.
    private static func withPendingChanges(
        _ stored: [TaskEvent],
        owner: PersistentIdentifier,
        in context: ModelContext
    ) -> [TaskEvent] {
        var events = stored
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
        // In the order they were made, which is the order the stored list
        // kept them in while they were unsaved.
        if unsaved.count > 1 { unsaved.sort { $0.creationSequence < $1.creationSequence } }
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
        let usesIndex = TaskOwnerPredicate.usesRelationshipIndex(for: owner, in: context)
        let predicate = usesIndex
            ? TaskOwnerPredicate.events(ownedBy: owner)
            : #Predicate<TaskEvent> { $0.task?.persistentModelID == owner }
        // For identifiers only: `rows(_:matching:in:)` says why.
        var descriptor = FetchDescriptor<TaskEvent>(predicate: predicate)
        descriptor.includePendingChanges = false
        // Rows are kept for the main thread's tasks only, and for the few
        // read most recently: a kept list holds every event of its task in
        // memory. Any other read fetches and keeps nothing.
        guard Thread.isMainThread else {
            guard let ids = try? context.fetchIdentifiers(descriptor) else { return nil }
            return rows(ids, matching: predicate, in: context)
        }
        let kept: TaskStoredHistory
        if let existing = task.storedHistory {
            kept = existing
        } else {
            kept = TaskStoredHistory()
            task.storedHistory = kept
        }
        noteKept(task)
        // Read before asking the store, so a save that lands during the read
        // makes the next one ask again.
        let saved = saves.withLock { $0 }
        if !usesIndex, saved.observed, kept.saveCount == saved.count { return kept.events }
        kept.saveCount = nil

        guard let ids = try? context.fetchIdentifiers(descriptor) else { return nil }
        if ids == kept.ids {
            kept.saveCount = saved.count
            return kept.events
        }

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
                kept.saveCount = saved.count
                return events
            }
        }
        guard let rows = rows(ids, matching: predicate, in: context) else { return nil }
        kept.events = rows
        kept.ids = rows.map(\.persistentModelID)
        kept.saveCount = saved.count
        return rows
    }

    /// The stored rows `ids` names, in that order, as `context` holds them,
    /// or nil when the store could not be read.
    ///
    /// Never by a fetch that leaves out pending changes. On a context holding
    /// unsaved edits, that fetch writes the stored values back over every row
    /// it returns and over the runs it prefetches for them, and leaves them
    /// marked changed, so the next save stores the old values: a redaction, a
    /// run link or a run's end would be undone by whichever history read came
    /// between the edit and its save. Asking for identifiers that way is
    /// safe; it makes no objects.
    ///
    /// A plain fetch keeps the edits but also answers what this context has
    /// not saved, so its rows are matched to `ids` here. An unsaved row is
    /// left for `withPendingChanges`; a stored row this context deleted or
    /// moved away is taken from the context, as the store still lists it.
    private static func rows(
        _ ids: [PersistentIdentifier],
        matching predicate: Predicate<TaskEvent>,
        in context: ModelContext
    ) -> [TaskEvent]? {
        var descriptor = FetchDescriptor<TaskEvent>(predicate: predicate)
        descriptor.relationshipKeyPathsForPrefetching = [\TaskEvent.run]
        guard let fetched = try? context.fetch(descriptor) else { return nil }
        // With nothing unsaved, the same rows in the same order. With
        // anything unsaved, SwiftData returns the rows in an order of its own.
        if fetched.count == ids.count, zip(fetched, ids).allSatisfy({ $0.persistentModelID == $1 }) {
            return fetched
        }
        var byID: [PersistentIdentifier: TaskEvent] = [:]
        byID.reserveCapacity(fetched.count)
        for model in context.deletedModelsArray + context.changedModelsArray {
            if let event = model as? TaskEvent { byID[event.persistentModelID] = event }
        }
        for event in fetched { byID[event.persistentModelID] = event }
        // A row another context deleted after `ids` was read is left out.
        return ids.compactMap { byID[$0] }
    }

    /// Tasks whose stored rows are kept, least recently read first. Main
    /// thread only.
    private static var keptTasks: [WeakTask] = []
    private static let keptTaskLimit = 8

    private static func noteKept(_ task: AgentTask) {
        if let last = keptTasks.last, last.task === task { return }
        keptTasks.removeAll { $0.task == nil || $0.task === task }
        keptTasks.append(WeakTask(task: task))
        while keptTasks.count > keptTaskLimit {
            keptTasks.removeFirst().task?.storedHistory = nil
        }
    }

    private struct WeakTask {
        weak var task: AgentTask?
    }

    // MARK: - Creation order

    private static let sequence = OSAllocatedUnfairLock<UInt64>(initialState: 0)

    /// The next number in the order events are made in this process.
    static func nextCreationSequence() -> UInt64 {
        sequence.withLock { value in
            value += 1
            return value
        }
    }

    /// A row added by identifier is read from the store on its own when it
    /// is first used; above this many, one fetch for all rows is cheaper.
    private static let resolvedOneByOne = 64

    /// Every event row of `task` in `context` that matches a narrower rule,
    /// pending inserts included and pending deletes left out. When the store
    /// cannot be read the answer is empty and the failure is logged; a rule
    /// that must not act on a failed read uses `checkedStoredEvents`.
    static func storedEvents(
        of task: AgentTask,
        in context: ModelContext,
        indexed: Predicate<TaskEvent>? = nil,
        portable: Predicate<TaskEvent>? = nil
    ) -> [TaskEvent] {
        do {
            return try checkedStoredEvents(of: task, in: context, indexed: indexed, portable: portable)
        } catch {
            log.error("task_events_read_failed task=\(task.id.uuidString, privacy: .public) error=\(error.localizedDescription, privacy: .public)")
            return []
        }
    }

    /// `storedEvents`, throwing when the store cannot be read. Tries the
    /// indexed predicate, then the portable one, before it gives up.
    static func checkedStoredEvents(
        of task: AgentTask,
        in context: ModelContext,
        indexed: Predicate<TaskEvent>? = nil,
        portable: Predicate<TaskEvent>? = nil
    ) throws -> [TaskEvent] {
        let owner = task.persistentModelID
        let indexed = indexed ?? TaskOwnerPredicate.events(ownedBy: owner)
        // By owner, never by the task's UUID alone: an imported copy can share
        // the UUID, and the deletion rule must not reach its rows.
        let portable = portable ?? #Predicate<TaskEvent> { $0.task?.persistentModelID == owner }
        let usesIndex = TaskOwnerPredicate.usesRelationshipIndex(for: owner, in: context)
        var descriptor = FetchDescriptor(predicate: usesIndex ? indexed : portable)
        descriptor.relationshipKeyPathsForPrefetching = [\TaskEvent.run]
        do {
            return try context.fetch(descriptor)
        } catch {
            guard usesIndex else { throw error }
            descriptor.predicate = portable
            return try context.fetch(descriptor)
        }
    }
}

/// A task's stored event rows as last read, with the identifiers the store
/// returned for them. `TaskEventOwnership.history` owns it and checks it
/// against the store before every use; nothing else reads or writes it.
final class TaskStoredHistory {
    var ids: [PersistentIdentifier] = []
    var events: [TaskEvent] = []
    /// The process's save count when `ids` last matched the store.
    var saveCount: UInt64?
}
