import Foundation
import SwiftData
import ASTRAModels

/// The protected owner journal, as the recovery policies read it.
///
/// `RuntimeExecutionOwnerStore` answers from disk, at the moment it is asked.
/// `RuntimeExecutionOwnerJournalSnapshot` answers from one earlier read, so a
/// view can evaluate the same policy without opening a receipt in `body`.
protocol RuntimeExecutionOwnerJournalSource {
    /// The receipt saved for `taskID`: under `taskOwnerID`'s scoped name, or
    /// the legacy unscoped one when `taskOwnerID` is nil.
    func receipt(taskID: UUID, taskOwnerID: PersistentIdentifier?) throws -> RuntimeExecutionOwnerRecord?
    /// Every receipt `record` retains, newest first, each with its verified
    /// release projected. Throws when any of them cannot be read.
    func retainedReceipts(of record: RuntimeExecutionOwnerRecord) throws -> [RuntimeExecutionOwnerRecord]
}

extension RuntimeExecutionOwnerStore: RuntimeExecutionOwnerJournalSource {
    func receipt(taskID: UUID, taskOwnerID: PersistentIdentifier?) throws -> RuntimeExecutionOwnerRecord? {
        try read(taskID: taskID, taskOwnerID: taskOwnerID)
    }

    func retainedReceipts(of record: RuntimeExecutionOwnerRecord) throws -> [RuntimeExecutionOwnerRecord] {
        try retainedExecutions(of: record)
    }
}

/// One task's journal entries, read in a single pass that can run off the
/// main actor, then answered from memory.
///
/// It holds what `RuntimeRecoveryPresentation` asks for and nothing else: the
/// scoped and the legacy receipt, the chain each one retains, and, for a
/// receipt that may be an unlaunched preparation, the chain of the settled
/// receipt it continues (`RuntimeCompletedUserTurnContinuation.settledPredecessor`).
/// A question outside that set fails closed as unreadable rather than reading
/// the disk, so a policy change that asks for more shows up in the tests that
/// pin the blocked message, not as a main-thread read.
///
/// A snapshot is display evidence. Retry, Resume and admission read the
/// journal again, under its lock, before they act.
struct RuntimeExecutionOwnerJournalSnapshot: RuntimeExecutionOwnerJournalSource, Sendable {
    /// Where to read and for which task, captured on the main actor so that
    /// `read()` can run anywhere.
    struct Request: Sendable {
        let root: URL
        let taskID: UUID
        let taskOwnerID: PersistentIdentifier

        @MainActor
        init(task: AgentTask, context: ModelContext) {
            root = RuntimeExecutionOwner.store(in: context).root
            taskID = task.id
            taskOwnerID = task.persistentModelID
        }

        func read() -> RuntimeExecutionOwnerJournalSnapshot {
            RuntimeExecutionOwnerJournalSnapshot(store: RuntimeExecutionOwnerStore(root: root),
                                                 taskID: taskID, taskOwnerID: taskOwnerID)
        }

        /// Off the main actor, on the global executor, and nil when the
        /// refresh that asked was superseded before the read began.
        /// `nonisolated async` rather than `Task.detached`, which inherits no
        /// cancellation and would finish every superseded read.
        nonisolated func loaded() async -> RuntimeExecutionOwnerJournalSnapshot? {
            guard !Task.isCancelled else { return nil }
            return read()
        }
    }

    private struct Receipt: Sendable {
        let taskOwnerID: PersistentIdentifier?
        let result: Result<RuntimeExecutionOwnerRecord?, any Error>
    }

    private struct Retained: Sendable {
        let record: RuntimeExecutionOwnerRecord
        let result: Result<[RuntimeExecutionOwnerRecord], any Error>
    }

    let taskID: UUID
    private let receipts: [Receipt]
    private let retained: [Retained]
    /// Whether a stopped run's group had not emptied, or
    /// a receipt another app process wrote names a process that was
    /// alive, or could not be ruled out, when the journal was read. That
    /// process's exit writes no receipt and posts nothing here, yet it can
    /// change the answers, so a view showing them reads again while this holds.
    let awaitsForeignProcessExit: Bool

    /// Reads on the calling thread, for callers already on the main actor
    /// that need an answer now. A view uses `Request.read()` off the main actor.
    @MainActor
    static func read(task: AgentTask, context: ModelContext) -> Self {
        Request(task: task, context: context).read()
    }

    init(store: RuntimeExecutionOwnerStore, taskID: UUID, taskOwnerID: PersistentIdentifier) {
        // The same two reads, in the same order, as `RuntimeTaskOwnerJournal.read`.
        let owners: [PersistentIdentifier?] = [taskOwnerID, nil]
        let receipts = owners.map { owner in
            Receipt(taskOwnerID: owner, result: Result { try store.read(taskID: taskID, taskOwnerID: owner) })
        }
        var retained: [Retained] = []
        var deciding = receipts.compactMap { try? $0.result.get() }
        func history(of record: RuntimeExecutionOwnerRecord) -> [RuntimeExecutionOwnerRecord]? {
            if let known = retained.first(where: { Self.sameHistory($0.record, record) }) {
                return try? known.result.get()
            }
            let result = Result { try store.retainedExecutions(of: record) }
            retained.append(Retained(record: record, result: result))
            return try? result.get()
        }
        for case .success(let record?) in receipts.map(\.result) {
            guard let chain = history(of: record),
                  let predecessor = RuntimeCompletedUserTurnContinuation.settledPredecessor(of: record, in: chain) else { continue }
            deciding.append(predecessor)
            _ = history(of: predecessor)
        }
        self.taskID = taskID
        self.receipts = receipts
        self.retained = retained
        let here = RuntimeProcessIdentity.read(ProcessInfo.processInfo.processIdentifier)
        let records = receipts.compactMap { try? $0.result.get() } + retained.flatMap { (try? $0.result.get()) ?? [] }
        awaitsForeignProcessExit = records.contains { Self.waitsOnForeignProcess($0, here: here) }
            || deciding.contains(where: Self.waitsOnStoppedGroup)
    }

    /// A receipt this app process wrote changes only through code that
    /// announces it. One another app process wrote can change the answers when a
    /// process it names exits: its app process (`canRecoverPreparation`), its
    /// provider (`RuntimeSessionInspection`) or the process its stop proof
    /// covers (`canReplace`). `.unknown` counts: it reads `.absent` once that
    /// process is gone.
    static func waitsOnForeignProcess(_ record: RuntimeExecutionOwnerRecord, here: RuntimeProcessIdentity?) -> Bool {
        guard record.appProcess != here else { return false }
        return [record.appProcess, record.providerProcess, record.stopProof?.process]
            .contains { $0.map { $0.presence != .absent } ?? false }
    }

    /// A stopped run's leftover group empties without a word from anyone,
    /// whichever app process wrote the receipt. Asked only of a receipt that
    /// can admit the next message, never of the older history, and only where
    /// the group is all that is missing: nothing else changes by itself.
    static func waitsOnStoppedGroup(_ record: RuntimeExecutionOwnerRecord) -> Bool {
        guard record.stoppedGroupMayEmptyLater, record.sessionVerificationPending != true, record.settlementInProgress == false,
              record.settlementLocalWorkStopped == true, record.settlementToolsStopped == true,
              let proof = record.stopProof, proof.executionID == record.executionID,
              proof.process == record.providerProcess else { return false }
        return !proof.process.processAndGroupAreAbsent
    }

    func receipt(taskID: UUID, taskOwnerID: PersistentIdentifier?) throws -> RuntimeExecutionOwnerRecord? {
        guard taskID == self.taskID,
              let entry = receipts.first(where: { $0.taskOwnerID == taskOwnerID }) else {
            throw RuntimeExecutionOwnerStore.Failure.unreadable
        }
        return try entry.result.get()
    }

    func retainedReceipts(of record: RuntimeExecutionOwnerRecord) throws -> [RuntimeExecutionOwnerRecord] {
        guard let entry = retained.first(where: { Self.sameHistory($0.record, record) }) else {
            throw RuntimeExecutionOwnerStore.Failure.unreadable
        }
        return try entry.result.get()
    }

    /// `RuntimeExecutionOwnerStore.retainedExecutions(of:)` reads only these
    /// fields of the receipt it is given. The policy asks about a receipt
    /// whose `state` it may have reconciled, so the rest must not matter.
    /// Compared with `==`, never hashed: a decoded `PersistentIdentifier`
    /// equals the live one without hashing the same.
    private static func sameHistory(_ lhs: RuntimeExecutionOwnerRecord, _ rhs: RuntimeExecutionOwnerRecord) -> Bool {
        lhs.taskID == rhs.taskID && lhs.ownerID == rhs.ownerID && lhs.taskOwnerID == rhs.taskOwnerID
            && lhs.executionID == rhs.executionID && lhs.retainedExecutionHead == rhs.retainedExecutionHead
    }
}

extension Notification.Name {
    /// Posted after a task's protected owner journal is written, and when this
    /// app starts or stops owning the task's execution. The object is a
    /// `RuntimeExecutionOwnerJournalChange`.
    static let runtimeExecutionOwnerJournalDidChange = Notification.Name("astra.runtimeExecutionOwnerJournalDidChange")
}

/// Names the task whose journal answers may have changed.
///
/// The journal is a folder of protected files, and nothing a view observes
/// moves exactly when it changes: a reservation release or a reconciliation
/// rewrites it without touching the task's runs. Every write goes through
/// `RuntimeExecutionOwnerStore.Lease`, so that is where a projection of it
/// learns it is stale. The in-process owner set counts too, because
/// `RuntimeSessionInspection` reads whether the execution is owned here.
struct RuntimeExecutionOwnerJournalChange: Equatable, Sendable {
    let taskID: UUID

    static func post(taskID: UUID) {
        NotificationCenter.default.post(name: .runtimeExecutionOwnerJournalDidChange,
                                        object: RuntimeExecutionOwnerJournalChange(taskID: taskID))
    }
}
