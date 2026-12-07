import Foundation
import SwiftData

/// Reads only the rows a rule needs, through the caller's model context.
/// SwiftData owns pending changes, rollback and run state; no mutable mirror
/// can authorize a turn or select a checkout using an obsolete value.
///
/// Filtering in the store avoids faulting every tool event on every read.
/// Imported copies may share UUIDs, so a UUID narrows the query but the
/// persistent owner decides which rows belong to this task.
///
/// Each event read offers two predicates for the same rows. The portable one
/// is the optional chain, which every supported system runs and which scans
/// the whole event table. The indexed one is used where SwiftData can run it;
/// see `TaskOwnerPredicate`.
public enum TaskHistoryRead {
    /// Every event of the task, including agent metadata, in one fetch. This
    /// is what `AgentTask.events` returns.
    public static func events(for task: AgentTask) -> [TaskEvent] {
        guard let context = task.modelContext else { return task.ownedDetachedEvents }
        return TaskEventOwnership.history(of: task, in: context)
    }

    public static func events(for task: AgentTask, ofTypes types: Set<String>) -> [TaskEvent] {
        let taskID = task.id
        let values = Array(types)
        let indexed = TaskOwnerPredicate.events(ownedBy: task.persistentModelID, types: values)
        return events(task: task, indexed: indexed, portable: #Predicate<TaskEvent> {
            $0.task?.id == taskID && values.contains($0.type)
        }, matches: { types.contains($0.type) })
    }

    /// Prefix rules intentionally include future execution-request event kinds.
    public static func events(for task: AgentTask, ofTypes types: Set<String>, orTypePrefix prefix: String) -> [TaskEvent] {
        let taskID = task.id
        let values = Array(types)
        let indexed = TaskOwnerPredicate.events(ownedBy: task.persistentModelID, types: values, orTypePrefix: prefix)
        return events(task: task, indexed: indexed, portable: #Predicate<TaskEvent> {
            $0.task?.id == taskID && (values.contains($0.type) || $0.type.starts(with: prefix))
        }, matches: { types.contains($0.type) || $0.type.hasPrefix(prefix) })
    }

    /// Legacy payloads without a run binding still need their latest saved or
    /// pending occurrence, without faulting unrelated tool output into the UI.
    public static func events(for task: AgentTask, matchingPayload payload: String) -> [TaskEvent] {
        let taskID = task.id
        let indexed = TaskOwnerPredicate.events(ownedBy: task.persistentModelID, payload: payload)
        return events(task: task, indexed: indexed, portable: #Predicate<TaskEvent> {
            $0.task?.id == taskID && $0.payload == payload
        }, matches: { $0.payload == payload })
    }

    /// A run summary needs all of that run's event kinds, including future
    /// provider evidence, without loading unrelated turns.
    public static func events(for task: AgentTask, runID: UUID) -> [TaskEvent] {
        let taskID = task.id
        let indexed = TaskOwnerPredicate.events(ownedBy: task.persistentModelID, runID: runID)
        return events(task: task, indexed: indexed, portable: #Predicate<TaskEvent> {
            $0.task?.id == taskID && $0.run?.id == runID
        }, matches: { $0.run?.id == runID })
    }

    /// Whether the task has any event, saved or not. When the store cannot
    /// answer, the answer is yes: this is for rules that delete what has no
    /// history, and they must not act on a failed read.
    public static func hasEvents(for task: AgentTask) -> Bool {
        guard let context = task.modelContext else { return !task.ownedDetachedEvents.isEmpty }
        TaskEventOwnership.storeDetachedEvents(of: task, in: context)
        let owner = task.persistentModelID
        var descriptor = FetchDescriptor(predicate: TaskOwnerPredicate.pick(
            for: owner, in: context,
            indexed: TaskOwnerPredicate.events(ownedBy: owner),
            portable: #Predicate<TaskEvent> { $0.task?.persistentModelID == owner }
        ))
        descriptor.fetchLimit = 1
        guard let count = try? context.fetchCount(descriptor) else { return true }
        return count > 0
    }

    /// The task's events that are inserted and not saved yet. A caller that
    /// must undo its own inserts after a failed save notes these first and
    /// deletes what was added since, without reading the saved history.
    public static func unsavedEvents(for task: AgentTask) -> [TaskEvent] {
        guard let context = task.modelContext else { return task.ownedDetachedEvents }
        TaskEventOwnership.storeDetachedEvents(of: task, in: context)
        let owner = task.persistentModelID
        return context.insertedModelsArray.compactMap { $0 as? TaskEvent }
            .filter { !$0.isDeleted && $0.task?.persistentModelID == owner }
    }

    /// Which events a task had at one moment, so a failed change can delete
    /// the ones it added and nothing else.
    ///
    /// When the whole history can be read, `added` is every event since the
    /// mark, as the stored list used to answer. When it could not be read at
    /// the mark, an empty "before" would make every saved event look new and
    /// an undo would delete the task's history; `added` then answers only
    /// the events inserted and not saved since the mark.
    public struct Mark {
        private let all: Set<UUID>?
        private let unsaved: Set<UUID>

        @MainActor
        public init(_ task: AgentTask) {
            unsaved = Set(TaskHistoryRead.unsavedEvents(for: task).map(\.id))
            if let context = task.modelContext {
                TaskEventOwnership.storeDetachedEvents(of: task, in: context)
                let owner = task.persistentModelID
                all = (try? TaskEventOwnership.checkedStoredEvents(of: task, in: context))
                    .map { Set($0.filter { !$0.isDeleted && $0.task?.persistentModelID == owner }.map(\.id)) }
            } else {
                all = Set(task.ownedDetachedEvents.map(\.id))
            }
        }

        /// The task's events added since the mark.
        @MainActor
        public func added(to task: AgentTask) -> [TaskEvent] {
            if let all {
                return TaskHistoryRead.events(for: task).filter { !$0.isDeleted && !all.contains($0.id) }
            }
            return TaskHistoryRead.unsavedEvents(for: task).filter { !unsaved.contains($0.id) }
        }
    }

    /// `records(for:ofTypes:)`, throwing when the store cannot be read, for a
    /// rule that must not act on a read that failed (a guard against posting
    /// something twice, say). The other reads answer an empty list instead.
    public static func checkedRecords(for task: AgentTask, ofTypes types: Set<String>) throws -> [TaskEventRecord] {
        let values = Array(types)
        let indexed = TaskOwnerPredicate.events(ownedBy: task.persistentModelID, types: values)
        let taskID = task.id
        let portable = #Predicate<TaskEvent> { $0.task?.id == taskID && values.contains($0.type) }
        guard let context = task.modelContext else {
            if task.launchHistoryUnreadable { throw TaskEventOwnership.EventsUnreadable() }
            return task.ownedDetachedEvents.filter { !$0.isDeleted && types.contains($0.type) }
                .map(TaskEventRecord.init(event:)).sorted(by: TaskEventRecord.isChronologicallyOrdered)
        }
        TaskEventOwnership.storeDetachedEvents(of: task, in: context)
        let owner = task.persistentModelID
        return try TaskEventOwnership.checkedStoredEvents(of: task, in: context, indexed: indexed, portable: portable)
            .filter { !$0.isDeleted && $0.task?.persistentModelID == owner && types.contains($0.type) }
            .map(TaskEventRecord.init(event:)).sorted(by: TaskEventRecord.isChronologicallyOrdered)
    }

    public static func records(for task: AgentTask, ofTypes types: Set<String>) -> [TaskEventRecord] {
        events(for: task, ofTypes: types)
            .map(TaskEventRecord.init(event:))
            .sorted(by: TaskEventRecord.isChronologicallyOrdered)
    }

    public static func event(id eventID: UUID, in task: AgentTask) -> TaskEvent? {
        let taskID = task.id
        let indexed = TaskOwnerPredicate.events(ownedBy: task.persistentModelID, id: eventID)
        return events(task: task, indexed: indexed, portable: #Predicate<TaskEvent> {
            $0.task?.id == taskID && $0.id == eventID
        }, matches: { $0.id == eventID }).first
    }

    public static func record(id eventID: UUID, in task: AgentTask) -> TaskEventRecord? {
        event(id: eventID, in: task).map(TaskEventRecord.init(event:))
    }

    /// `record(id:in:)`, throwing when the store cannot be read, for a rule
    /// that fails work when the event is absent: nil then means "not there".
    public static func checkedRecord(id eventID: UUID, in task: AgentTask) throws -> TaskEventRecord? {
        let taskID = task.id
        let indexed = TaskOwnerPredicate.events(ownedBy: task.persistentModelID, id: eventID)
        let portable = #Predicate<TaskEvent> { $0.task?.id == taskID && $0.id == eventID }
        guard let context = task.modelContext else {
            if task.launchHistoryUnreadable { throw TaskEventOwnership.EventsUnreadable() }
            return task.ownedDetachedEvents.first { !$0.isDeleted && $0.id == eventID }.map(TaskEventRecord.init(event:))
        }
        TaskEventOwnership.storeDetachedEvents(of: task, in: context)
        let owner = task.persistentModelID
        return try TaskEventOwnership.checkedStoredEvents(of: task, in: context, indexed: indexed, portable: portable)
            .first { !$0.isDeleted && $0.task?.persistentModelID == owner && $0.id == eventID }
            .map(TaskEventRecord.init(event:))
    }

    public static func contains(eventID: UUID, in task: AgentTask) -> Bool {
        event(id: eventID, in: task) != nil
    }

    public static func runs(for task: AgentTask) -> [TaskRunRecord] {
        let taskID = task.id
        let owner = task.persistentModelID
        let descriptor = FetchDescriptor<TaskRun>(predicate: #Predicate { $0.task?.id == taskID })
        let rows = task.modelContext.flatMap { try? $0.fetch(descriptor) } ?? task.runs
        return rows.filter { !$0.isDeleted && $0.task?.persistentModelID == owner }.map {
            TaskRunRecord(id: $0.id, startedAt: $0.startedAt, runStatus: $0.status, stopReason: $0.stopReason)
        }
    }

    private static func events(
        task: AgentTask,
        indexed: Predicate<TaskEvent>,
        portable: Predicate<TaskEvent>,
        matches: (TaskEvent) -> Bool
    ) -> [TaskEvent] {
        guard let context = task.modelContext else {
            return task.ownedDetachedEvents.filter { !$0.isDeleted && matches($0) }
        }
        // Events attached before the task was stored belong to every answer.
        TaskEventOwnership.storeDetachedEvents(of: task, in: context)
        let owner = task.persistentModelID
        return TaskEventOwnership.storedEvents(of: task, in: context, indexed: indexed, portable: portable)
            .filter { !$0.isDeleted && $0.task?.persistentModelID == owner && matches($0) }
    }
}
