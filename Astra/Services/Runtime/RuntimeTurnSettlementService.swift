import Foundation
import SwiftData
import ASTRACore
import ASTRAModels
import ASTRAPersistence

/// Durable run events own the two boundaries: result captured, then verdict
/// committed. Workers, plans and startup use this same protocol. A captured
/// result is never a reason to launch the original provider turn again.
@MainActor
enum RuntimeTurnSettlementService {
    struct ApprovedPlan: Codable {
        let plan: TaskPlanPayload
        let step: TaskPlanPayloadStep?
    }

    struct Checkpoint: Codable {
        var version = 1
        let requestID: UUID?
        let result: AgentProcessResult
        let runtime: AgentRuntimeID
        let phase: RunPhase
        let executionPath: String
        let launchSnapshot: AgentTaskLaunchSnapshot
        let permissionPolicy: PermissionPolicy
        let sandboxEnforcement: ExecutionSandboxEnforcement?
        var verifierRuntime: AgentUtilityRuntimeConfiguration
        let timeoutSeconds: TimeInterval
        let budgetEnforcementMode: String
        let effectiveTokenBudget: Int
        let tokensUsed: Int
        let agentReportedError: Bool
        let cancelled: Bool
        let failureDiagnostic: AgentRuntimeFailureDiagnostic?
        let approvedPlan: ApprovedPlan?
        let chainedGoal: String
        let scheduleID: UUID?
        var sessionMessage: String? = nil
        /// The persisted execution owner includes every retry and recovery of this request.
        var requestTokensUsed: Int? = nil
        var budgetTokensUsed: Int { requestTokensUsed ?? tokensUsed }
    }

    struct Verdict: Codable {
        var version = 1
        let requestState: TaskTurnRequestState
        let reason: String
        let chainedTaskID: UUID?
        let chainedGoal: String?
        let scheduleID: UUID?
    }

    enum Failure: Error {
        case missingCheckpoint, incompatibleCheckpoint, recoverySubmissionFailed, invalidRequestOwner, rejectedRequestTransition
    }

    static func checkpoint(for run: TaskRun, task: AgentTask) throws -> Checkpoint? {
        guard let event = TaskEventTypeLookup.first(
            ofType: TaskEventTypes.System.runtimeResultCaptured.rawValue, task: task, run: run
        ) else { return nil }
        var value = try JSONDecoder().decode(Checkpoint.self, from: Data(event.payload.utf8))
        guard value.version == 1 else { throw Failure.incompatibleCheckpoint }
        // The task says whose project it is; older checkpoints do not.
        value.verifierRuntime.project = .of(task)
        return value
    }

    static func verdict(for run: TaskRun, task: AgentTask) -> Verdict? {
        TaskEventTypeLookup.first(
            ofType: TaskEventTypes.System.runtimeTurnSettled.rawValue, task: task, run: run
        ).flatMap { event in
            guard let value = try? JSONDecoder().decode(Verdict.self, from: Data(event.payload.utf8)), value.version == 1 else { return nil }
            return value
        }
    }

    static func hasUnsettledResult(task: AgentTask, run: TaskRun) -> Bool {
        TaskEventTypeLookup.first(
            ofType: TaskEventTypes.System.runtimeResultCaptured.rawValue, task: task, run: run
        ) != nil && verdict(for: run, task: task) == nil
    }

    /// Whether a run's provider finished its work. Auto allows a connector the
    /// run reached for only then (`BrokeredCredentialApprovalDiscovery`): a
    /// cancelled run is the user saying stop, and a run that failed, timed
    /// out, or was stopped by policy, budget, or repetition did not finish.
    /// The verdicts the outcome reads from the checkpoint count too: a
    /// provider that reported an error but exited 0, and usage over a hard
    /// budget, both end the run as failed.
    static func finishedCleanly(checkpoint: Checkpoint, taskStatus: TaskStatus) -> Bool {
        let budget = AgentRuntimeBudgetSnapshot(effectiveTokenBudget: checkpoint.effectiveTokenBudget,
                                                tokensUsed: checkpoint.budgetTokensUsed)
        let overBudget = AgentRuntimeBudgetPolicy.shouldTreatAsBudgetExceeded(
            result: checkpoint.result,
            budget: budget,
            budgetEnforcementMode: BudgetEnforcementMode(rawValue: checkpoint.budgetEnforcementMode) ?? .hardStop
        )
        return finishedCleanly(result: checkpoint.result, cancelled: checkpoint.cancelled, taskStatus: taskStatus,
            agentReportedError: checkpoint.agentReportedError, overBudget: overBudget)
    }

    static func finishedCleanly(result: AgentProcessResult, cancelled: Bool, taskStatus: TaskStatus,
                                agentReportedError: Bool, overBudget: Bool) -> Bool {
        guard !cancelled, taskStatus != .cancelled else { return false }
        guard result.exitCode == 0 || result.terminatedAfterTerminalProgress else { return false }
        guard result.providerTurnEnded != false, !agentReportedError, !overBudget else { return false }
        return !result.timedOut
            && !result.policyViolation
            && !result.policyApprovalRequired
            && !result.maxTurnsExceeded
            && !result.budgetExceeded
            && !result.repetitionKilled
            && (result.runtimeStopReason?.isEmpty ?? true)
    }

    /// The only normal/restart settlement pipeline. Streaming transport has
    /// already ended; completion effects require its committed return value.
    static func settle(checkpoint: Checkpoint, task: AgentTask, run: TaskRun, modelContext: ModelContext,
                       executionOwner: RuntimeExecutionOwner? = nil,
                       permissionPromotionPersistence: (() throws -> Void)? = nil,
                       verdictPersistence: (() throws -> Void)? = nil,
                       sessionProjection: (() -> Bool)? = nil, autoExport: Bool = true) async -> Bool {
        if verdict(for: run, task: task) != nil { return true }
        let admission = executionOwner.map(RuntimeExecutionOwner.SettlementAdmission.acquired)
            ?? RuntimeExecutionOwner.acquireSettlement(task: task, run: run, context: modelContext)
        if admission.mustDefer { return false }
        defer { withExtendedLifetime(admission) {} }
        let owner = admission.owner
        defer { if executionOwner == nil { owner?.finish() } }
        guard let owner else {
            pauseForReconciliation(task: task, run: run, modelContext: modelContext,
                reason: "runtime_settlement_uncertain",
                message: "ASTRA could not verify exclusive ownership of validation. Existing work was preserved and recovery is blocked.")
            return commit(checkpoint: checkpoint, task: task, run: run, modelContext: modelContext,
                persist: verdictPersistence, autoExport: autoExport)
        }
        let mayLaunchValidation = owner.record.canReplace
            || RuntimeCompletedUserTurnContinuation.onlyReservesForStoppedGroup(owner.record, context: modelContext)
        do { try owner.beginSettlement() } catch {
            reportPersistenceFailure(task: task, run: run, modelContext: modelContext)
            return false
        }
        let scope = RuntimeSettlementExecutionScope(mayLaunch: mayLaunchValidation)
        owner.settlementScope = scope
        scope.executionOwner = owner
        defer { owner.settlementScope = nil }
        if owner.record.cancellationRequested == true { scope.cancel() }
        let result = await RuntimeSettlementExecutionScope.$current.withValue(scope) {
            await settleOwned(checkpoint: checkpoint, task: task, run: run, modelContext: modelContext,
                permissionPromotionPersistence: permissionPromotionPersistence, verdictPersistence: verdictPersistence,
                sessionProjection: sessionProjection, autoExport: autoExport)
        }
        scope.seal()
        do { try owner.completeSettlement(localWorkStopped: scope.localWorkStopped, toolsStopped: scope.toolsStopped) }
        catch { return false }
        return result
    }

    private static func settleOwned(checkpoint: Checkpoint, task: AgentTask, run: TaskRun, modelContext: ModelContext,
                       permissionPromotionPersistence: (() throws -> Void)?, verdictPersistence: (() throws -> Void)?,
                       sessionProjection: (() -> Bool)?, autoExport: Bool) async -> Bool {
        do {
            if let id = checkpoint.requestID {
                guard let owner = try TaskTurnRequestRepository.request(id: id, in: modelContext),
                      (try TaskTurnRequestOwnership.resolve(owner, in: modelContext))?.persistentModelID == task.persistentModelID, owner.runID == run.id else { throw Failure.invalidRequestOwner }
            }
            var alreadyPrepared = false
            if let prepared = try RuntimeSettlementProgress.prepared(task: task, run: run) {
                RuntimeSettlementProgress.restore(prepared, task: task, modelContext: modelContext)
                alreadyPrepared = prepared.finalizationComplete ?? true
            } else if RuntimeSettlementProgress.event(TaskEventTypes.System.runtimeSettlementStarted, task: task, run: run) != nil {
                pauseForReconciliation(task: task, run: run, modelContext: modelContext,
                    reason: "runtime_settlement_uncertain",
                    message: "Result settlement was interrupted before validation finished. Review validation and external changes before retrying; ASTRA did not rerun them.")
                return commit(checkpoint: checkpoint, task: task, run: run, modelContext: modelContext,
                    persist: verdictPersistence, autoExport: autoExport)
            } else {
                modelContext.insert(TaskEvent(task: task, eventType: TaskEventTypes.System.runtimeSettlementStarted,
                    payload: "Outcome settlement started. Validation must not be replayed without a prepared result.", run: run))
                try save(task: task, modelContext: modelContext, operation: "runtime_settlement_started", persist: nil,
                    autoExport: autoExport)
                try await RuntimeTurnOutcomeService.apply(checkpoint: checkpoint, task: task, run: run,
                    modelContext: modelContext, permissionPromotionPersistence: permissionPromotionPersistence)
                // Deleted while validation ran: nothing is left to settle.
                guard !RuntimeSettlementCancellation.isGone(task: task, run: run) else { return false }
                RuntimeSettlementCancellation.applyIfNeeded(task: task, run: run, context: modelContext)
                await validatePlan(checkpoint: checkpoint, task: task, run: run, modelContext: modelContext)
                guard !RuntimeSettlementCancellation.isGone(task: task, run: run) else { return false }
                // Validation effects are durable before writing derived files.
                // Projection I/O failures can retry without re-executing work.
                RuntimeSettlementProgress.stagePrepared(task: task, run: run, modelContext: modelContext,
                    finalizationComplete: false)
                try save(task: task, modelContext: modelContext, operation: "runtime_outcome_validated", persist: nil,
                    autoExport: autoExport)
            }
            let request = try checkpoint.requestID.flatMap { try TaskTurnRequestRepository.request(id: $0, in: modelContext) }
            let message = checkpoint.sessionMessage ?? request?.executionPolicySnapshot?.turnIntentSnapshot?.acceptedTurn ?? task.goal
            // One scan of the task folder, off the main actor, for the turn
            // record here and the handoff and checkpoint in finalization. This
            // is the hop finalization made anyway, taken one step earlier.
            let outputs = await AgentRuntimeRunPersistence.prepareOutputs(for: task, run: run)
            // Deleted while its folder was walked: nothing is left to settle.
            guard !RuntimeSettlementCancellation.isGone(task: task, run: run) else { return false }
            guard outputs.reading({ sessionProjection?() ?? AgentRuntimeRunPersistence.recordSessionTurn(task: task, run: run,
                message: message, outputObservation: outputs.observation) }) else {
                throw Failure.recoverySubmissionFailed
            }
            if alreadyPrepared {
                return commit(checkpoint: checkpoint, task: task, run: run, modelContext: modelContext,
                    persist: verdictPersistence, autoExport: autoExport)
            }
            guard await AgentRuntimeRunPersistence.finalizeAndPersist(task: task, run: run,
                modelContext: modelContext, phase: checkpoint.phase, preparedOutputs: outputs, autoExport: autoExport,
                persist: {
                    RuntimeSettlementCancellation.applyIfNeeded(task: task, run: run, context: modelContext)
                    RuntimeSettlementProgress.stagePrepared(task: task, run: run, modelContext: modelContext)
                    do {
                        try save(task: task, modelContext: modelContext, operation: "runtime_outcome_prepared", persist: nil,
                            autoExport: autoExport)
                    } catch { return false }
                    return commit(checkpoint: checkpoint, task: task, run: run, modelContext: modelContext,
                        persist: verdictPersistence, autoExport: autoExport)
                }) else {
                reportPersistenceFailure(task: task, run: run, modelContext: modelContext)
                return false
            }
            return true
        } catch {
            if run.typedStopReason == .permissionApprovalRequired,
               TaskRuntimePermissionOpenRequestStore.hasOpenRequest(for: task) {
                // The provider stopped for permission. If the promotion save
                // failed transiently, commit that pause with the captured
                // result; a later user approval must not wait behind a running
                // request whose provider has already exited.
                TaskPermissionContinuation.reportPromotionPersistenceFailure(task: task, run: run, modelContext: modelContext)
                return commit(checkpoint: checkpoint, task: task, run: run, modelContext: modelContext,
                    autoExport: autoExport)
            }
            reportPersistenceFailure(task: task, run: run, modelContext: modelContext)
            return false
        }
    }

    /// Called only after the provider event queue is drained. Receipts and the
    /// result checkpoint share a save; no process callback can save a receipt.
    static func capture(_ checkpoint: Checkpoint, task: AgentTask, run: TaskRun,
                        modelContext: ModelContext, persist: (() throws -> Void)? = nil) throws {
        if try self.checkpoint(for: run, task: task) == nil {
            modelContext.insert(TaskEvent.structuredPayloadEvent(task: task,
                type: TaskEventTypes.System.runtimeResultCaptured.rawValue, payload: checkpoint, run: run))
        }
        LivePermissionApprovalRecovery.stageAcknowledgements(task: task, run: run,
            requestIDs: checkpoint.result.acknowledgedPermissionRequestIDs, modelContext: modelContext)
        try save(task: task, modelContext: modelContext, operation: "runtime_result_captured", persist: persist)
    }

    /// Resolves live delivery before any completion/plan verdict. A successful
    /// write without completion is uncertain; a known unwritten response can
    /// safely transfer the granted authority to a continuation of this turn.
    static func reconcilePermissions(checkpoint: Checkpoint, task: AgentTask, run: TaskRun,
                                     modelContext: ModelContext, persist: (() throws -> Void)? = nil,
                                     includeOpenRequests: Bool = true) throws -> Bool {
        let missing = try LivePermissionApprovalRecovery.unacknowledgedCommits(task: task, run: run,
            acknowledgedRequestIDs: checkpoint.result.acknowledgedPermissionRequestIDs, modelContext: modelContext)
        if !missing.isEmpty {
            if missing.contains(where: { checkpoint.result.writtenPermissionRequestIDs.contains($0.requestID) }) {
                pauseForReconciliation(task: task, run: run, modelContext: modelContext)
            } else {
                run.recordPermissionApprovalRequired()
                TaskStateMachine.pauseForRuntimePermission(task, modelContext: modelContext)
                if let plan = checkpoint.approvedPlan, let step = plan.step {
                    TaskPlanService.recordStepProgress(type: TaskPlanEventTypes.stepStarted, planID: plan.plan.planID,
                        stepID: step.id, status: .running, task: task, modelContext: modelContext, run: run,
                        reason: "Approved response was not written; continuation must finish this step.")
                }
            }
            return true
        }
        guard includeOpenRequests else { return false }
        return try TaskPermissionContinuation.applyBlockingOutcomeIfNeeded(task: task, run: run,
            modelContext: modelContext, persist: persist)
    }

    static func validatePlan(checkpoint: Checkpoint, task: AgentTask, run: TaskRun,
                             modelContext: ModelContext) async {
        guard let plan = checkpoint.approvedPlan else { return }
        if task.status == .completed {
            let accepted: Bool
            if let step = plan.step {
                accepted = await ApprovedPlanRuntimeSettlement.finalizeApprovedPlanStep(step, plan: plan.plan,
                    task: task, workspacePath: checkpoint.executionPath,
                    sandboxEnforcementSnapshot: checkpoint.sandboxEnforcement,
                    modelContext: modelContext, verifierRuntime: checkpoint.verifierRuntime)
            } else {
                accepted = await ApprovedPlanRuntimeSettlement.finalizeApprovedFullPlan(plan.plan, task: task,
                    workspacePath: checkpoint.executionPath, sandboxEnforcementSnapshot: checkpoint.sandboxEnforcement,
                    modelContext: modelContext, verifierRuntime: checkpoint.verifierRuntime)
            }
            if !accepted, run.status == .completed {
                run.status = .failed
                run.typedStopReason = .custom("approved_plan_finalization_rejected")
            }
        } else if task.isTerminal {
            TaskPlanService.recordExecutionFailed(planID: plan.plan.planID, task: task,
                modelContext: modelContext, reason: task.status.rawValue)
        }
    }

    /// The terminal request, verdict and continuation/effect intent are saved
    /// together. Failed persistence leaves the checkpoint recoverable and
    /// never releases a chained task or schedule result.
    @discardableResult
    static func commit(checkpoint: Checkpoint, task: AgentTask, run: TaskRun, modelContext: ModelContext,
                       persist: (() throws -> Void)? = nil, autoExport: Bool = true) -> Bool {
        if verdict(for: run, task: task) != nil { return true }
        RuntimeSettlementCancellation.applyIfNeeded(task: task, run: run, context: modelContext)
        var transitionedRequest: TaskTurnRequest?
        var priorRequest: TaskTurnRequestSnapshot?
        do {
            if RuntimeSettlementProgress.event(TaskEventTypes.System.runtimeOutcomePrepared, task: task, run: run) == nil {
                RuntimeSettlementProgress.stagePrepared(task: task, run: run, modelContext: modelContext)
            }
            let request = try checkpoint.requestID.flatMap { try TaskTurnRequestRepository.request(id: $0, in: modelContext) }
            if checkpoint.requestID != nil {
                guard let request, (try TaskTurnRequestOwnership.resolve(request, in: modelContext))?.persistentModelID == task.persistentModelID, request.runID == run.id else {
                    throw Failure.invalidRequestOwner
                }
            }
            transitionedRequest = request
            priorRequest = request?.snapshot
            let state: TaskTurnRequestState = run.status == .completed ? .completed : run.status == .cancelled ? .cancelled : .failed
            if let request {
                let transition = TaskTurnRequestStateMachine.transition(request, to: state, runID: run.id,
                    terminalReason: run.stopReason.isEmpty ? run.status.rawValue : run.stopReason)
                guard transition.rejection == nil else { throw Failure.rejectedRequestTransition }
            }
            let adapter = AgentRuntimeAdapterRegistry.adapter(for: checkpoint.runtime)
            let requests = try TaskTurnRequestRepository.requests(for: task, in: modelContext)
            let latest = checkpoint.requestID == nil || requests.last?.id == checkpoint.requestID
            let completed = task.status == .completed && state == .completed && latest && !task.isDone
            let chain = completed && checkpoint.phase == .run && adapter.performsPostRunFollowUps(phase: checkpoint.phase)
                && !checkpoint.chainedGoal.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            let event = TaskEvent.structuredPayloadEvent(task: task, type: TaskEventTypes.System.runtimeTurnSettled.rawValue,
                payload: Verdict(requestState: state, reason: run.stopReason, chainedTaskID: chain ? UUID() : nil,
                    chainedGoal: chain ? checkpoint.chainedGoal : nil,
                    scheduleID: task.isTerminal && latest ? checkpoint.scheduleID : nil), run: run)
            modelContext.insert(event)
            let recoveryCount = try LivePermissionApprovalRecovery.recoverForSettlement(task: task, run: run,
                modelContext: modelContext, acknowledgedRequestIDs: checkpoint.result.acknowledgedPermissionRequestIDs, persist: {
                    try save(task: task, modelContext: modelContext, operation: "runtime_turn_settled", persist: persist,
                        autoExport: autoExport)
                })
            if recoveryCount == 0 {
                try save(task: task, modelContext: modelContext, operation: "runtime_turn_settled", persist: persist,
                    autoExport: autoExport)
            }
            RuntimeSettlementProgress.pruneSettledCaptures(task: task, modelContext: modelContext)
            do { try save(task: task, modelContext: modelContext, operation: "runtime_checkpoint_pruned", persist: nil, autoExport: autoExport) }
            catch { AppLogger.error("Settled runtime checkpoint cleanup will be retried.", category: "Persistence") }
            return true
        } catch {
            if let transitionedRequest, let priorRequest {
                TaskTurnRequestStateMachine.restoreUncommittedTransition(transitionedRequest, snapshot: priorRequest)
            }
            // Delete only the tentative verdict. Captured result/receipts must
            // remain staged so a later save cannot discard observed execution.
            for event in task.events where event.run?.id == run.id
                && event.type == TaskEventTypes.System.runtimeTurnSettled.rawValue { modelContext.delete(event) }
            reportPersistenceFailure(task: task, run: run, modelContext: modelContext)
            return false
        }
    }

    static func dispatchChainedTask(task: AgentTask, run: TaskRun, modelContext: ModelContext) {
        guard let verdict = verdict(for: run, task: task), let id = verdict.chainedTaskID,
              let goal = verdict.chainedGoal, !task.isDone,
              RuntimeSettlementProgress.event(TaskEventTypes.System.runtimeChainedWorkDispatched, task: task, run: run) == nil else { return }
        // Older dispatches had no typed receipt. Their durable chained event
        // still proves dispatch, even if the user subsequently deleted the child.
        if task.events.contains(where: { !$0.isDeleted && $0.type == TaskEventTypes.Task.chained.rawValue
            && ($0.run?.id == run.id || ($0.run == nil && $0.timestamp >= (run.completedAt ?? run.startedAt))) }) {
            modelContext.insert(TaskEvent(task: task, eventType: TaskEventTypes.System.runtimeChainedWorkDispatched,
                payload: id.uuidString, run: run))
            WorkspacePersistenceCoordinator.saveAndAutoExport(workspace: task.workspace, modelContext: modelContext)
            return
        }
        ChainedTaskSubmissionService.create(from: task, run: run, modelContext: modelContext, taskID: id, goal: goal)
    }

    /// The consumed intent is persisted with the schedule projection, so a
    /// crash cannot publish it twice. Legacy results retain their old route.
    /// A run that waited for a person has a verdict without the schedule: its
    /// first request says which run it is.
    static func stageScheduleRouting(task: AgentTask, scheduleID: UUID, modelContext: ModelContext) -> Bool {
        guard let run = task.runs.max(by: { $0.startedAt < $1.startedAt }) else { return true }
        guard !hasUnsettledResult(task: task, run: run) else { return false }
        if let verdict = verdict(for: run, task: task), verdict.scheduleID != scheduleID {
            guard verdict.scheduleID == nil, task.originScheduleID == scheduleID,
                  RoutineThread.isRunThatWentOn(task, in: modelContext) else { return false }
        }
        // A failed read must not route the same result twice: answer "already
        // routed".
        guard let routed = try? TaskHistoryRead.checkedRecords(
                  for: task, ofTypes: [TaskEventTypes.System.runtimeScheduleResultRouted.rawValue]),
              !routed.contains(where: { $0.runID == run.id }) else { return false }
        modelContext.insert(TaskEvent(task: task, eventType: TaskEventTypes.System.runtimeScheduleResultRouted,
            payload: scheduleID.uuidString, run: run))
        return true
    }

    static func pauseForReconciliation(task: AgentTask, run: TaskRun, modelContext: ModelContext,
        reason: String = "permission_delivery_uncertain",
        message: String = "Approval was saved, but ASTRA cannot confirm the provider's result. Review existing results and external changes before retrying. No automatic replay was started.") {
        run.status = .failed
        run.typedStopReason = .custom(reason)
        TaskStateMachine.pauseForRuntimeReview(task, modelContext: modelContext)
        if !task.events.contains(where: { $0.run?.id == run.id
            && $0.type == TaskEventTypes.System.runtimeReconciliationRequired.rawValue }) {
            modelContext.insert(TaskEvent(task: task, eventType: TaskEventTypes.System.runtimeReconciliationRequired,
                payload: message, run: run))
        }
    }

    static func reportPersistenceFailure(task: AgentTask, run: TaskRun, modelContext: ModelContext) {
        AppLogger.audit(.taskFailed, category: "Persistence", taskID: task.id,
            fields: ["operation": "runtime_settlement", "result": "not_committed"], level: .error)
        TaskStateMachine.pauseForRuntimeReview(task, modelContext: modelContext)
        if !task.events.contains(where: { $0.run?.id == run.id && $0.type == TaskEventTypes.System.error.rawValue
            && $0.payload.contains("settlement could not be saved") }) {
            modelContext.insert(TaskEvent(task: task, eventType: TaskEventTypes.System.error,
                payload: "The result settlement could not be saved. ASTRA stopped before follow-up work; the captured result remains available for recovery.", run: run))
        }
    }

    private static func save(task: AgentTask, modelContext: ModelContext, operation: String,
                             persist: (() throws -> Void)?, autoExport: Bool = true) throws {
        if let persist { try persist() }
        else if autoExport {
            try WorkspacePersistenceCoordinator.saveAndAutoExportOrThrow(workspace: task.workspace,
                modelContext: modelContext, taskID: task.id, auditFields: ["operation": operation])
        } else {
            try WorkspacePersistenceCoordinator.saveWithoutAutoExportOrThrow(workspace: task.workspace,
                modelContext: modelContext, taskID: task.id, auditFields: ["operation": operation])
        }
    }
}
