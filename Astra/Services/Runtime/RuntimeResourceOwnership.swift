import Foundation
import SwiftData
import ASTRAModels

/// A projection of protected journals. Audit records can require a fence when
/// authority disappears, but can never authorize release or a new execution.
@MainActor
enum RuntimeResourceOwnership {
    nonisolated static func retainsResources(_ record: RuntimeExecutionOwnerRecord) -> Bool {
        // A receipt saved before `endedBeforeLaunch` existed never had its release recorded.
        record.resourcesReleased != true && !record.canRecoverPreparation && !(record.endedBeforeLaunch && record.canReplace)
    }

    /// `audits` keeps the decoded ownership events between reads; without
    /// it every read decodes every one of them again.
    static func claims(in store: RuntimeExecutionOwnerStore, context: ModelContext? = nil, excluding taskID: UUID? = nil,
                       excludingOwner: PersistentIdentifier? = nil, audits decodes: RuntimeOwnershipAuditDecodes? = nil,
                       readRetained: (URL) throws -> RuntimeExecutionOwnerRecord? = RuntimeExecutionOwnerStore.read) throws -> [TaskResourceLockClaim] {
        let records = try store.records()
        // A missing current journal can leave many audit roots sharing the
        // same retained history. Cache only protected reads within this scan;
        // each traversal still validates attribution/cycles and each audit
        // still contributes its own identities, never proof of release.
        var retainedReads: [URL: RuntimeExecutionOwnerRecord] = [:]
        func readOnce(_ url: URL) throws -> RuntimeExecutionOwnerRecord? {
            if let cached = retainedReads[url] { return cached }
            let record = try readRetained(url)
            retainedReads[url] = record
            return record
        }
        // Resolve legacy attribution without mutating it, including during queue
        // projection before the receiver acquires its real execution lease.
        var legacyOwners: [UUID: StoredModelID] = [:]
        if let context {
            for record in records where record.taskOwnerID == nil {
                legacyOwners[record.taskID] = try? RuntimeTaskOwnerJournal.legacyOwner(record, context: context)
            }
        }
        var claims: [TaskResourceLockClaim] = []
        let excluded = excludingOwner.map(StoredModelID.init)
        for record in records where !(record.taskID == taskID && (record.taskOwnerID ?? legacyOwners[record.taskID]) == excluded) && retainsResources(record) {
            claims += try RuntimeNativeSessionOwnership.claims(record, store: store, readRetained: readOnce)
            if let captured = record.resourceClaims { claims += captured; continue }
            // Pre-upgrade receipts have no captured resource identity. Only a
            // verifiably ended owner can be omitted; unknown ownership blocks.
            let lease = try store.acquire(taskID: record.taskID, taskOwnerID: record.taskOwnerID)
            defer { withExtendedLifetime(lease) {} }
            guard record.canReplace || record.canBeginNewTurn else { throw RuntimeExecutionOwnerStore.Failure.unreadable }
        }
        if let context {
            // A legacy current journal may have replaced a safely ended older
            // owner before persistent row attribution existed. Resolve the
            // current receipt to its unique local row, just as journal reads do;
            // older audit projections of that same row are not extra owners.
            // Ambiguous/imported rows keep their fallback fences.
            let type = "runtime.execution_ownership"
            let events = try context.fetch(FetchDescriptor<TaskEvent>(predicate: #Predicate { $0.type == type }))
            let audits = (decodes ?? RuntimeOwnershipAuditDecodes()).records(of: events)
            // A year of history has far more events than tasks: each task's
            // stored identity is worked out once for the whole scan.
            var storedOwners: [PersistentIdentifier: StoredModelID] = [:]
            func owns(_ task: AgentTask?, _ owner: StoredModelID) -> Bool {
                guard let task else { return false }
                let live = task.persistentModelID
                if let known = storedOwners[live] { return known == owner }
                let stored = StoredModelID(live)
                storedOwners[live] = stored
                return stored == owner
            }
            for (event, audit) in audits {
                guard !records.contains(where: { record in
                          guard record.taskID == audit.taskID, let eventTask = event.task,
                                let owner = record.taskOwnerID ?? legacyOwners[record.taskID] else { return false }
                          if owns(eventTask, owner) { return true }
                          // A fork preserves its source's history verbatim. It
                          // cannot recreate old source reservations alongside
                          // that source's still-authoritative current journal.
                          // With no verified source journal the fallback stays.
                          return eventTask.id != audit.taskID && eventTask.forkedFromID == audit.taskID
                              && (audit.taskOwnerID == nil || audit.taskOwnerID == owner)
                              && (context.model(for: owner.lookupID) as? AgentTask)?.id == audit.taskID
                              && audits.contains { native, receipt in
                                  receipt == audit && owns(native.task, owner)
                              }
                      }),
                      !(audit.taskID == taskID && event.task?.persistentModelID == excludingOwner) else { continue }
                guard let captured = audit.resourceClaims else { throw RuntimeExecutionOwnerStore.Failure.unreadable }
                claims += captured
                claims += try RuntimeNativeSessionOwnership.claims(audit, store: store, readRetained: readOnce)
            }
        }
        var seen: Set<TaskResourceLockClaim> = []
        return claims.filter { seen.insert($0).inserted }
    }

    /// A settled worker can retire its process-local lease while its protected
    /// receipt continues to reserve every resource. Keeping both copies leaves
    /// an obsolete lease behind when a later turn replaces the current receipt.
    /// This does not certify tool cleanup or release durable ownership.
    static func canRetireLocalClaims(_ claims: [TaskResourceLockClaim], task: AgentTask,
                                     context: ModelContext) throws -> Bool {
        guard !claims.isEmpty, task.modelContext === context,
              let record = try RuntimeTaskOwnerJournal.read(task: task, context: context),
              retainsResources(record),
              RuntimeCompletedUserTurnContinuation.hasSettledTurn(record, task: task, context: context),
              let durable = record.resourceClaims else { return false }
        let lease = try RuntimeExecutionOwner.store(in: context).acquire(taskID: record.taskID, taskOwnerID: record.taskOwnerID)
        defer { withExtendedLifetime(lease) {} }
        guard try RuntimeTaskOwnerJournal.read(task: task, context: context) == record else { return false }
        return claims.allSatisfy { claim in
            claim.taskID == task.id && durable.contains { held in
                held.taskID == task.id && held.resourceKind == claim.resourceKind
                    && held.resourceKey == claim.resourceKey
                    && held.coversAccess(of: claim)
            }
        }
    }

    static func permitsRelease(_ claims: [TaskResourceLockClaim], store: RuntimeExecutionOwnerStore,
                               context: ModelContext? = nil) throws -> Bool {
        let retained = Set(try self.claims(in: store, context: context, audits: .shared))
        return !claims.contains(where: retained.contains)
    }
}

/// Ownership events decoded by an earlier read. Every read of who holds
/// what fetches every `runtime.execution_ownership` event in the store and
/// used to decode each one again: about 1,550 events and 3 MB of JSON in a
/// store with a year of history, at every send, launch and turn end.
///
/// A decode depends on nothing but the event's payload text, and an entry
/// answers only for that exact text, so a kept answer is the one a fresh
/// decode would give. Each read keeps only the events it was given.
@MainActor
final class RuntimeOwnershipAuditDecodes {
    /// For the app's own reads. Tests that count decodes make their own.
    static let shared = RuntimeOwnershipAuditDecodes()

    private var decoded: [PersistentIdentifier: (payload: String, record: RuntimeExecutionOwnerRecord?)] = [:]
    private(set) var decodeCount = 0

    func records(of events: [TaskEvent]) -> [(TaskEvent, RuntimeExecutionOwnerRecord)] {
        var kept: [PersistentIdentifier: (payload: String, record: RuntimeExecutionOwnerRecord?)] = [:]
        kept.reserveCapacity(events.count)
        var records: [(TaskEvent, RuntimeExecutionOwnerRecord)] = []
        records.reserveCapacity(events.count)
        for event in events {
            let id = event.persistentModelID, payload = event.payload
            let record: RuntimeExecutionOwnerRecord?
            if let known = decoded[id], known.payload == payload {
                record = known.record
            } else {
                record = try? JSONDecoder().decode(RuntimeExecutionOwnerRecord.self, from: Data(payload.utf8))
                decodeCount += 1
            }
            kept[id] = (payload, record)
            if let record { records.append((event, record)) }
        }
        decoded = kept
        return records
    }
}
