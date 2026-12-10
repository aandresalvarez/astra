import Foundation
import SwiftData

/// Which tasks carry a portable task ID, as the store last answered for a
/// main-thread model context: `TaskTurnRequestOwnership.candidates`' answer
/// on the main thread.
///
/// No index serves a lookup by portable ID, so each store read walks the
/// task table, and an open task asks on every body pass of its view (its
/// transcript's requests, its dock, its recovery notice). A task's ID is set
/// before its first save and never changes, so the stored answer can change
/// only when some model context saves. The identifiers the store returned
/// are therefore kept, and trusted while the process's save count is the one
/// they were read at (`TaskEventOwnership.observedSaveCount`): the rule the
/// kept event history already follows.
///
/// Every call still applies what its context has not saved, as a fetch with
/// pending changes does: an unsaved copy is added, a row whose ID was changed
/// in memory follows its new ID, and a row deleted in this context is left
/// out. The store is asked for identifiers only, without pending changes, so
/// the context's loaded graph is not refreshed.
enum TaskTurnRequestOwnerCandidates {
    /// Main thread only: the kept lists are not locked.
    static func candidates(taskID: UUID, in context: ModelContext) throws -> [AgentTask] {
        let kept = keptLists(for: context)
        let saveCount = TaskEventOwnership.observedSaveCount
        let identifiers: [PersistentIdentifier]
        if let saveCount, let list = kept.lists[taskID], list.saveCount == saveCount {
            identifiers = list.identifiers
            kept.touch(taskID)
        } else {
            var descriptor = FetchDescriptor<AgentTask>(predicate: #Predicate { $0.id == taskID })
            descriptor.includePendingChanges = false
            identifiers = try context.fetchIdentifiers(descriptor)
            kept.storeReads += 1
            kept.keep(identifiers, for: taskID, saveCount: saveCount)
        }
        let stored = try identifiers.map { identifier in
            guard let task = context.model(for: identifier) as? AgentTask else {
                throw CocoaError(.fileReadCorruptFile)
            }
            return task
        }
        return withPendingChanges(stored, taskID: taskID, in: context)
    }

    /// How many times `context` has asked the store, while its lists are kept.
    /// For tests that bound the reads of a pass.
    static func storeReadCount(in context: ModelContext) -> Int {
        guard Thread.isMainThread, let kept = keptByContext[ObjectIdentifier(context)], kept.context === context else { return 0 }
        return kept.storeReads
    }

    /// The stored candidates changed by what `context` has not saved.
    private static func withPendingChanges(
        _ stored: [AgentTask], taskID: UUID, in context: ModelContext
    ) -> [AgentTask] {
        guard context.hasChanges else { return stored }
        var tasks = stored
        var listed = Set(tasks.map(ObjectIdentifier.init))
        var gone = Set<ObjectIdentifier>()
        for model in context.deletedModelsArray {
            if let task = model as? AgentTask { gone.insert(ObjectIdentifier(task)) }
        }
        for model in context.changedModelsArray {
            guard let task = model as? AgentTask, !task.isDeleted else { continue }
            if task.id != taskID {
                gone.insert(ObjectIdentifier(task))
            } else if listed.insert(ObjectIdentifier(task)).inserted {
                tasks.append(task)
            }
        }
        for model in context.insertedModelsArray {
            guard let task = model as? AgentTask, !task.isDeleted, task.id == taskID,
                  listed.insert(ObjectIdentifier(task)).inserted else { continue }
            tasks.append(task)
        }
        if !gone.isEmpty { tasks.removeAll { gone.contains(ObjectIdentifier($0)) } }
        return tasks
    }

    // MARK: - Kept lists

    /// One context's lists, by portable task ID, most recently used last.
    private final class KeptLists {
        weak var context: ModelContext?
        var lists: [UUID: (identifiers: [PersistentIdentifier], saveCount: UInt64)] = [:]
        var order: [UUID] = []
        var storeReads = 0

        init(context: ModelContext) { self.context = context }

        /// A list read before any save was observed is not kept: a save
        /// could not be told apart from no save.
        func keep(_ identifiers: [PersistentIdentifier], for taskID: UUID, saveCount: UInt64?) {
            guard let saveCount else {
                lists[taskID] = nil
                order.removeAll { $0 == taskID }
                return
            }
            lists[taskID] = (identifiers, saveCount)
            touch(taskID)
            while order.count > TaskTurnRequestOwnerCandidates.keptTaskLimit {
                lists[order.removeFirst()] = nil
            }
        }

        func touch(_ taskID: UUID) {
            if order.last == taskID { return }
            order.removeAll { $0 == taskID }
            order.append(taskID)
        }
    }

    /// Lists for the few tasks read most recently in each context: an open
    /// task's view asks about one task, the services it calls about a few.
    static let keptTaskLimit = 64
    private static let keptContextLimit = 8
    private static var keptByContext: [ObjectIdentifier: KeptLists] = [:]

    /// A context that has gone away leaves its lists behind until the next
    /// new context comes; a new context at the same address does not inherit
    /// them, since the kept reference to the old one is then nil.
    private static func keptLists(for context: ModelContext) -> KeptLists {
        let key = ObjectIdentifier(context)
        if let kept = keptByContext[key], kept.context === context { return kept }
        keptByContext = keptByContext.filter { $0.key != key && $0.value.context != nil }
        if keptByContext.count >= keptContextLimit { keptByContext.removeAll() }
        let kept = KeptLists(context: context)
        keptByContext[key] = kept
        return kept
    }
}
