import Foundation
import SwiftData
import ASTRAModels
import ASTRAPersistence

@MainActor
enum RuntimeTurnSettlementRecoveryService {
    /// Runs before orphan recovery. A saved approval without a captured result
    /// cannot prove whether the process used it; preserve authority and require
    /// reconciliation rather than automatically executing external work again.
    static func prepare(modelContext: ModelContext, autoExport: Bool = true) {
        let ownership = RuntimeStartupRecoveryOwnership(context: modelContext)
        defer { withExtendedLifetime(ownership) {} }
        let type = TaskEventTypes.Tool.permissionLiveApprovalCommitted.rawValue
        guard let events = try? modelContext.fetch(FetchDescriptor<TaskEvent>(predicate: #Predicate { $0.type == type })) else { return }
        var changed = false
        for event in events {
            guard let task = event.task, let run = event.run, ownership.claim(task.id), !task.isDone,
                  task.status != .cancelled,
                  RuntimeTurnSettlementService.verdict(for: run, task: task) == nil,
                  !RuntimeTurnSettlementService.hasUnsettledResult(task: task, run: run),
                  let commit = try? JSONDecoder().decode(LivePermissionApprovalRecovery.Commit.self, from: Data(event.payload.utf8)),
                  (try? TaskPermissionContinuation.isCurrent(commit.binding, task: task, modelContext: modelContext)) == true,
                  run.status == .running || !LivePermissionApprovalRecovery.hasDeliveryReceipt(requestID: commit.requestID, task: task, run: run)
            else { continue }
            RuntimeTurnSettlementService.pauseForReconciliation(task: task, run: run, modelContext: modelContext)
            changed = true
        }
        guard changed else { return }
        if autoExport {
            for workspace in Dictionary(events.compactMap { $0.task?.workspace }.map { ($0.id, $0) },
                                        uniquingKeysWith: { first, _ in first }).values {
                WorkspacePersistenceCoordinator.saveAndAutoExport(workspace: workspace, modelContext: modelContext)
            }
        } else {
            WorkspacePersistenceCoordinator.saveWithoutAutoExport(modelContext: modelContext)
        }
    }

    /// Resumes only local outcome/plan settlement. The queue is signalled after
    /// every verdict is saved; no original provider process is launched here.
    static func resume(modelContext: ModelContext, taskQueue: TaskQueue, autoExport: Bool = true) async {
        let captured = TaskEventTypes.System.runtimeResultCaptured.rawValue
        let settled = TaskEventTypes.System.runtimeTurnSettled.rawValue
        guard let events = try? modelContext.fetch(FetchDescriptor<TaskEvent>(predicate: #Predicate { $0.type == captured || $0.type == settled })) else { return }
        var seenRuns: Set<UUID> = []
        for event in events {
            guard let task = event.task, let run = event.run, !task.isDone, seenRuns.insert(run.id).inserted,
                  task.runs.max(by: { $0.startedAt < $1.startedAt })?.id == run.id else { continue }
            if RuntimeTurnSettlementService.verdict(for: run, task: task) == nil {
                do {
                    guard let checkpoint = try RuntimeTurnSettlementService.checkpoint(for: run, task: task) else { continue }
                    guard await RuntimeTurnSettlementService.settle(checkpoint: checkpoint, task: task,
                        run: run, modelContext: modelContext, autoExport: autoExport) else { continue }
                } catch {
                    let ownership = RuntimeStartupRecoveryOwnership(context: modelContext)
                    guard ownership.claim(task.id) else { continue }
                    defer { withExtendedLifetime(ownership) {} }
                    let snapshot = ExecutionMutationSnapshot(task)
                    RuntimeTurnSettlementService.reportPersistenceFailure(task: task, run: run, modelContext: modelContext)
                    do {
                        if autoExport {
                            try WorkspacePersistenceCoordinator.saveAndAutoExportOrThrow(workspace: task.workspace,
                                modelContext: modelContext, taskID: task.id)
                        } else {
                            try WorkspacePersistenceCoordinator.saveWithoutAutoExportOrThrow(workspace: task.workspace,
                                modelContext: modelContext, taskID: task.id)
                        }
                    } catch {
                        snapshot.restore(task, in: modelContext)
                        AppLogger.error("Checkpoint recovery failed to save its error outcome; existing state was preserved.", category: "Persistence")
                    }
                    continue
                }
            }
            let ownership = RuntimeStartupRecoveryOwnership(context: modelContext)
            guard ownership.claim(task.id) else { continue }
            defer { withExtendedLifetime(ownership) {} }
            if RuntimeSettlementProgress.pruneSettledCaptures(task: task, modelContext: modelContext) {
                do {
                    if autoExport {
                        try WorkspacePersistenceCoordinator.saveAndAutoExportOrThrow(workspace: task.workspace,
                            modelContext: modelContext, taskID: task.id)
                    } else {
                        try WorkspacePersistenceCoordinator.saveWithoutAutoExportOrThrow(workspace: task.workspace,
                            modelContext: modelContext, taskID: task.id)
                    }
                } catch {
                    AppLogger.error("Settled runtime checkpoint cleanup could not be persisted; it will retry on recovery.", category: "Persistence")
                }
            }
            RuntimeTurnSettlementService.dispatchChainedTask(task: task, run: run, modelContext: modelContext)
            // After its first turn a task can be the conversation of a person. Only
            // the second way knows a run that went on from a reply in a task whose
            // answer went where it goes before there were marks.
            if task.runs.count == 1, let id = RuntimeTurnSettlementService.verdict(for: run, task: task)?.scheduleID {
                taskQueue.routeScheduleResult(task: task, scheduleID: id, modelContext: modelContext)
            } else {
                taskQueue.routeRoutineRunThatWentOn(task, modelContext: modelContext)
            }
        }
    }
}
