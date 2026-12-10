import Foundation
import SwiftData
import ASTRAModels

/// Attributes protected receipts to a local row. Portable task/run UUIDs and
/// imported audit text cannot authorize borrowing another copy's execution.
@MainActor
enum RuntimeTaskOwnerJournal {
    /// - Parameter sharingID: Every task with `task`'s portable ID, from a
    ///   caller that has already fetched them all. See `legacyOwner`.
    /// - Parameter journal: Where the receipts come from; the store on disk
    ///   when nil. A view passes a `RuntimeExecutionOwnerJournalSnapshot`.
    static func read(
        task: AgentTask, context: ModelContext, sharingID: [AgentTask]? = nil,
        journal: (any RuntimeExecutionOwnerJournalSource)? = nil
    ) throws -> RuntimeExecutionOwnerRecord? {
        let journal = journal ?? RuntimeExecutionOwner.store(in: context)
        let scoped = try journal.receipt(taskID: task.id, taskOwnerID: task.persistentModelID)
        guard let legacy = try journal.receipt(taskID: task.id, taskOwnerID: nil) else { return scoped }
        let owner = try legacyOwner(legacy, context: context, sharingID: sharingID)
        guard owner == task.persistentModelID else { return scoped }
        guard scoped == nil else { throw RuntimeExecutionOwnerStore.Failure.unreadable }
        return legacy
    }

    static func acquire(task: AgentTask, context: ModelContext) throws -> RuntimeExecutionOwnerStore.Lease {
        if task.persistentModelID.storeIdentifier == nil {
            guard task.modelContext === context else { throw RuntimeExecutionOwnerStore.Failure.unreadable }
            try context.save()
        }
        let store = RuntimeExecutionOwner.store(in: context)
        let lease = try store.acquire(taskID: task.id, taskOwnerID: task.persistentModelID)
        guard let legacy = try store.read(taskID: task.id) else { return lease }
        let owner = try legacyOwner(legacy, context: context)
        if owner == task.persistentModelID { try lease.bindLegacy(legacy) }
        return lease
    }

    /// Attributes an unbound receipt to the one task whose own audit names it.
    ///
    /// The candidates are every task with the receipt's portable ID. No index
    /// serves that lookup, so it walks the task table. A caller that goes
    /// over several such receipts and has already fetched all the tasks
    /// sharing each ID passes them as `sharingID`; the audit and the
    /// one-owner rule are the same either way. Rows with another ID are
    /// ignored, so a supplied list can narrow nothing but what the caller
    /// left out: it must be complete.
    static func legacyOwner(
        _ record: RuntimeExecutionOwnerRecord, context: ModelContext, sharingID: [AgentTask]? = nil
    ) throws -> PersistentIdentifier {
        if let owner = record.taskOwnerID { return owner }
        let taskID = record.taskID
        let tasks: [AgentTask]
        if let sharingID {
            tasks = sharingID.filter { $0.id == taskID }
        } else {
            tasks = try context.fetch(FetchDescriptor<AgentTask>(predicate: #Predicate { $0.id == taskID }))
        }
        let owners = tasks.filter { task in
            TaskHistoryRead.events(for: task, ofTypes: [TaskEventTypes.System.runtimeExecutionOwnership.rawValue]).contains { event in
                guard event.type == TaskEventTypes.System.runtimeExecutionOwnership.rawValue,
                      let audit = try? JSONDecoder().decode(RuntimeExecutionOwnerRecord.self, from: Data(event.payload.utf8)) else { return false }
                return audit.taskID == record.taskID && audit.ownerID == record.ownerID
                    && audit.executionID == record.executionID
                    && (audit.taskOwnerID == nil || audit.taskOwnerID == task.persistentModelID)
            }
        }
        guard owners.count == 1, let owner = owners.first else { throw RuntimeExecutionOwnerStore.Failure.unreadable }
        return owner.persistentModelID
    }
}
