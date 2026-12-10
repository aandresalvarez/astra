import Foundation
import SwiftData
import SwiftUI
import ASTRAModels

/// Keeps `TaskMainView.recoveryJournalProjection` current.
///
/// `taskDecisionDockPresentation`, which `body` evaluates on every pass, used
/// to call `RuntimeRecoveryPresentation.blockedMessage` and
/// `RuntimeProviderResourceRegistry.retryableBlockedRun` itself. Both read the
/// protected owner journal: the task's receipt and then every receipt it
/// retains, one file open and JSON decode each, on the main thread. A long
/// task retains one receipt per turn; reopening one, that chain took 170–330
/// of about 3,800 busy main-thread samples.
///
/// Now `RuntimeExecutionOwnerJournalSnapshot` reads the journal off the main
/// actor, and the same rules are evaluated against it once per key change.
/// The journal stays the only owner: this is display state, and Retry, Resume
/// and admission read the journal again before acting.
///
/// Invalidation: the key holds the task's status, `updatedAt` (its events),
/// its latest run and run count, and a revision that
/// `TaskRecoveryJournalRefresh` moves when this task's journal is written,
/// when this app starts or stops owning its execution, and when the view's
/// context saves one of its runs or turn requests. Another app process's exit
/// moves none of these, so while a receipt it wrote names a live process the
/// refresh reads again every `foreignProcessRecheckInterval`.
extension TaskMainView {
    var recoveryJournalProjectionKey: TaskRecoveryJournalRefresh.Key {
        let snapshot = threadViewModel.snapshot
        return TaskRecoveryJournalRefresh.Key(
            ownerID: task.persistentModelID,
            status: task.status,
            updatedAt: task.updatedAt,
            runCount: snapshot?.totalRunCount ?? 0,
            latestRun: snapshot?.latestRun.map(TaskRecoveryJournalRefresh.RunKey.init)
        )
    }

    /// Returns whether the answer waits on another app process's exit
    /// (`RuntimeExecutionOwnerJournalSnapshot.awaitsForeignProcessExit`).
    func recomputeRecoveryJournalProjection() async -> Bool {
        let owner = task.persistentModelID
        // A running task shows no recovery block, and a provider switch is
        // offered only after a provider-resource stop: with neither possible
        // there is nothing to read.
        guard task.status != .running
                || threadViewModel.snapshot?.latestRun?.stopReason == RuntimeProviderResourceRegistry.Block.stopReason else {
            applyRecoveryJournalProjection(RuntimeRecoveryPresentation.Projection())
            return false
        }
        // Off the main actor, and cancelled with this `.task(id:)`.
        let journal = await RuntimeExecutionOwnerJournalSnapshot.Request(task: task, context: modelContext).loaded()
        // Under `.task(id:)`: don't apply a result whose inputs are now stale.
        // The rules read the model, so a task deleted meanwhile is left alone
        // too; a persisted deletion can leave `isDeleted` false, hence the context.
        guard let journal, !Task.isCancelled, !task.isDeleted, task.modelContext != nil,
              owner == task.persistentModelID else { return false }
        let startedAt = DispatchTime.now().uptimeNanoseconds
        let projection = RuntimeRecoveryPresentation.projection(task: task, context: modelContext, journal: journal)
        PerformanceTelemetry.logIfNeeded("task_recovery_journal_projection", start: startedAt,
            thresholdMilliseconds: PerformanceTelemetry.uiFrameThresholdMilliseconds,
            fields: ["task_status": task.status.rawValue], taskID: task.id)
        applyRecoveryJournalProjection(projection)
        return journal.awaitsForeignProcessExit
    }

    /// An equal value is not written back: each write is a `body` pass.
    private func applyRecoveryJournalProjection(_ projection: RuntimeRecoveryPresentation.Projection) {
        guard projection != recoveryJournalProjection else { return }
        recoveryJournalProjection = projection
    }
}

/// Rebuilds the projection when its key moves, and moves the key when the
/// journal or a relevant row changes.
///
/// The revision lives here, not on `TaskMainView`: a run saves often while it
/// streams, and a counter there would cost a full `body` pass per save. Here
/// it restarts only this `.task(id:)`, which skips the read while the task runs.
struct TaskRecoveryJournalRefresh: ViewModifier {
    struct RunKey: Equatable {
        let id: UUID
        let status: RunStatus
        let stopReason: String
        let completedAt: Date?

        init(_ run: TaskRunSnapshot) {
            id = run.id; status = run.status
            stopReason = run.stopReason; completedAt = run.completedAt
        }
    }

    struct Key: Equatable {
        let ownerID: PersistentIdentifier
        let status: TaskStatus
        let updatedAt: Date
        let runCount: Int
        let latestRun: RunKey?
    }

    private struct Trigger: Equatable {
        let key: Key
        let revision: Int
    }

    let key: Key
    let taskID: UUID
    let modelContext: ModelContext
    let recompute: () async -> Bool
    @State private var revision = 0

    /// How long the projection may lag another app process's exit.
    static let foreignProcessRecheckInterval: Duration = .seconds(5)

    func body(content: Content) -> some View {
        content
            .task(id: Trigger(key: key, revision: revision)) {
                await Self.refresh(every: Self.foreignProcessRecheckInterval, recompute)
            }
            .background {
                TaskRecoveryJournalChangeObserver(taskID: taskID, ownerID: key.ownerID, modelContext: modelContext) {
                    revision &+= 1
                }
            }
    }

    /// Runs `recompute`, then again after each `interval` while its answer
    /// waits on another app process's exit. A key or revision change cancels
    /// the `.task(id:)`, which ends the wait.
    static func refresh(every interval: Duration, _ recompute: () async -> Bool) async {
        while await recompute() {
            do { try await Task.sleep(for: interval) } catch { return }
        }
    }

    /// Whether the context is about to save a row the recovery rules read: one
    /// of this task's runs or turn requests. Reads pending changes only, before
    /// the save clears them; never a task relationship.
    @MainActor
    static func savesRecoveryInputs(in context: ModelContext, taskID: UUID, ownerID: PersistentIdentifier) -> Bool {
        for model in context.insertedModelsArray + context.changedModelsArray + context.deletedModelsArray {
            if let run = model as? TaskRun,
               run.task?.persistentModelID == ownerID || (run.isDeleted && run.task == nil) { return true }
            if let request = model as? TaskTurnRequest, request.isDeleted || request.taskID == taskID { return true }
        }
        return false
    }
}

/// Translates the journal's change signal and the view context's saves into
/// one refresh trigger. The journal signal is posted wherever its writer runs,
/// so it is received on the main run loop.
struct TaskRecoveryJournalChangeObserver: View {
    let taskID: UUID
    let ownerID: PersistentIdentifier
    let modelContext: ModelContext
    let onChange: () -> Void

    var body: some View {
        Color.clear
            .onReceive(NotificationCenter.default.publisher(for: .runtimeExecutionOwnerJournalDidChange)
                .receive(on: RunLoop.main)) { notification in
                guard let change = notification.object as? RuntimeExecutionOwnerJournalChange,
                      change.taskID == taskID else { return }
                onChange()
            }
            .onReceive(NotificationCenter.default.publisher(for: ModelContext.willSave, object: modelContext)) { _ in
                if TaskRecoveryJournalRefresh.savesRecoveryInputs(in: modelContext, taskID: taskID, ownerID: ownerID) {
                    onChange()
                }
            }
    }
}
