import Foundation
import SwiftData
import ASTRACore
import ASTRAModels
import ASTRAPersistence

/// Resolves execution intent from the durable approval and its originating turn.
/// No UI state or provider prose decides whether an approval restarts work.
@MainActor
enum TaskPermissionContinuation {
    static func capture(
        task: AgentTask,
        run: TaskRun,
        modelContext: ModelContext,
        mode: PermissionApprovalContinuation.Mode = .relaunch
    ) -> PermissionApprovalContinuation {
        let request = (try? TaskTurnRequestRepository.requests(for: task, in: modelContext))?
            .last { $0.runID == run.id }
        let source = request.flatMap { request in task.events.first { $0.id == request.sourceEventID } }
        let priorContinuation = source.flatMap(ExecutionRequestSubmissionService.decodeSourcePayload)?.permissionContinuation
        let userEvent = task.events
            .filter { $0.type == "user.message" && $0.timestamp <= run.startedAt }
            .max { $0.timestamp < $1.timestamp }
        let original = priorContinuation?.originalUserRequest
            ?? (source?.type == "user.message" ? source?.payload : nil)
            ?? request?.executionPolicySnapshot?.turnIntentSnapshot?.acceptedTurn
            ?? userEvent?.payload
            ?? task.goal
        return PermissionApprovalContinuation(
            runID: run.id,
            sourceEventID: source?.id ?? userEvent?.id,
            originalUserRequest: original,
            mode: mode
        )
    }

    static func binding(
        payload: String,
        task: AgentTask,
        modelContext: ModelContext
    ) -> PermissionApprovalContinuation? {
        let approval = PermissionApprovalEventPayload.decoded(from: payload)
        guard !isFutureUse(payload: payload, task: task) else { return nil }
        if let continuation = approval?.continuation { return continuation }
        // Older connector requests were actual blocked calls but labelled as
        // offers. Bind them to their event's run, never to the newest user turn.
        guard let event = task.events.filter({
            ($0.type == "permission.approval.requested" || $0.type == "permission.denied")
                && $0.payload == payload
        }).max(by: { $0.timestamp < $1.timestamp }), let run = event.run else { return nil }
        guard task.status == .pendingUser
            || approval?.requestID?.hasPrefix(BrokeredCredentialApprovalRecord.offerRequestIDPrefix) == true else {
            return nil
        }
        return capture(task: task, run: run, modelContext: modelContext)
    }

    nonisolated static func isFutureUse(payload: String, task: AgentTask) -> Bool {
        guard let approval = PermissionApprovalEventPayload.decoded(from: payload) else { return false }
        if let behavior = approval.behavior { return behavior == .futureUse }
        guard approval.requestID?.hasPrefix(BrokeredCredentialApprovalRecord.offerRequestIDPrefix) == true else { return false }
        let run = approval.continuation.flatMap { binding in task.runs.first { $0.id == binding.runID } }
            ?? TaskHistoryRead.events(for: task, matchingPayload: payload)
                .max(by: { $0.timestamp < $1.timestamp })?.run
        return run?.typedStopReason != .permissionApprovalRequired
    }

    nonisolated static func runtime(forRunID runID: UUID?, task: AgentTask) -> AgentRuntimeID {
        runID.flatMap { id in task.runs.first { $0.id == id }?.runtimeID }
            .flatMap(AgentRuntimeID.init(rawValue:)) ?? task.resolvedRuntimeID
    }

    static func reportPromotionPersistenceFailure(task: AgentTask, run: TaskRun, modelContext: ModelContext) {
        run.completedAt = Date()
        modelContext.insert(TaskEvent(task: task, eventType: TaskEventTypes.System.error,
            payload: "The permission pause could not be saved. Execution stopped before handoff; review this request before continuing.", run: run))
        WorkspacePersistenceCoordinator.saveAndAutoExport(workspace: task.workspace, modelContext: modelContext,
            taskID: task.id, auditFields: ["operation": "permission_promotion_failure_settlement"])
    }

    static func isCurrent(_ binding: PermissionApprovalContinuation, task: AgentTask, modelContext: ModelContext,
                          recoveringRestart: Bool = false) throws -> Bool {
        guard !task.isDone, let run = task.runs.first(where: { $0.id == binding.runID }) else { return false }
        let requests = try TaskTurnRequestRepository.requests(for: task, in: modelContext)
        // The answer of a routine that was added while this one waits is not a
        // later turn of the task. Everything else that is newer is.
        let newer = task.runs.filter { $0.id != run.id && $0.startedAt > run.startedAt }
        let turns = Set(requests.compactMap(\.runID))
        guard !newer.contains(where: { turns.contains($0.id) }),
              RoutineThread.addedRuns(among: newer, in: task, requests: requests, modelContext: modelContext).count == newer.count
        else { return false }
        // Such an answer also gives the task its own status, so the status alone
        // does not say that a person stopped this turn. The event does. A lost
        // connection has one too, but the work can go on after that.
        let stop = try TaskHistoryRead.checkedRecords(for: task, ofTypes: [
            TaskEventTypes.Task.interrupted.rawValue, TaskEventTypes.Task.cancelled.rawValue
        ]).last {
            $0.timestamp >= run.startedAt
                && ($0.type == TaskEventTypes.Task.cancelled.rawValue || run.typedStopReason != .runtimeConnectionLost)
        }
        if task.status == .cancelled || stop != nil {
            guard recoveringRestart, task.status == .cancelled, run.typedStopReason == .appRestarted,
                  stop?.type == TaskEventTypes.Task.interrupted.rawValue, stop?.runID == run.id else { return false }
        }
        // A queued user turn supersedes this request even before it gets a run.
        if let origin = requests.last(where: { $0.runID == run.id }),
           requests.contains(where: { $0.sequence > origin.sequence }) { return false }
        let cutoff = binding.sourceEventID.flatMap { id in task.events.first { $0.id == id }?.timestamp }
            ?? run.startedAt
        let messages = task.events.filter {
            $0.type == "user.message" && $0.id != binding.sourceEventID && $0.timestamp > cutoff
        }
        guard !messages.isEmpty else { return true }
        // Such an answer comes with a message, at the moment its run started.
        let sent = Set(requests.map(\.sourceEventID))
        let times = Set(messages.map(\.timestamp))
        let added = Set(RoutineThread.addedRuns(
            among: task.runs.filter { times.contains($0.startedAt) }, in: task, requests: requests, modelContext: modelContext
        ).map(\.startedAt))
        return messages.allSatisfy { !sent.contains($0.id) && added.contains($0.timestamp) }
    }

    static func turnIntent(_ binding: PermissionApprovalContinuation, task: AgentTask, sourceEventID: UUID, modelContext: ModelContext) -> TaskTurnIntentSnapshot {
        let origin = (try? TaskTurnRequestRepository.requests(for: task, in: modelContext))?
            .last(where: { $0.runID == binding.runID })?.executionPolicySnapshot?.turnIntentSnapshot
        let fallback = TaskTurnIntentResolver.capture(
            for: task, sourceEventID: sourceEventID, acceptedTurn: binding.originalUserRequest, includeTaskInputs: false
        )
        let intent = origin ?? fallback
        return TaskTurnIntentSnapshot(
            taskID: task.id, sourceEventID: sourceEventID, acceptedTurn: binding.originalUserRequest,
            inheritedTurn: intent.inheritedTurn, activeObjective: intent.activeObjective,
            attachmentPaths: intent.attachmentPaths, pinnedSkillIDs: intent.pinnedSkillIDs, isReferential: intent.isReferential,
            textEventIDs: intent.textEventIDs
        )
    }

    static func attach(_ payload: String, continuation: PermissionApprovalContinuation,
                       behavior: PermissionApprovalBehavior = .continueBlockedTurn) -> String {
        guard var decoded = PermissionApprovalEventPayload.decoded(from: payload) else { return payload }
        decoded.behavior = behavior
        decoded.continuation = continuation
        decoded.requestID = decoded.requestID ?? UUID().uuidString
        return decoded.encodedString() ?? payload
    }

    @discardableResult
    static func applyBlockingOutcomeIfNeeded(task: AgentTask, run: TaskRun, modelContext: ModelContext,
                                             persist: (() throws -> Void)? = nil) throws -> Bool {
        guard !task.isDone, task.status != .cancelled else { return false }
        let requests = TaskRuntimePermissionOpenRequestStore.openRequestPayloads(for: task).filter { payload in
            if let approval = PermissionApprovalEventPayload.decoded(from: payload),
               approval.behavior == .futureUse {
                return approval.requestID?.hasPrefix(BrokeredCredentialApprovalRecord.offerRequestIDPrefix) == true
                    && approval.continuation?.runID == run.id
            }
            return binding(payload: payload, task: task, modelContext: modelContext)?.runID == run.id
        }
        guard !requests.isEmpty else { return false }
        for payload in requests where PermissionApprovalEventPayload.decoded(from: payload)?.behavior == .futureUse {
            let promoted = attach(payload, continuation: capture(task: task, run: run, modelContext: modelContext))
            TaskRuntimePermissionOpenRequestStore.recordOpenRequest(payload: promoted, task: task)
            modelContext.insert(TaskEvent(task: task, eventType: TaskEventTypes.Tool.permissionApprovalRequested,
                payload: promoted, run: run))
        }
        run.recordPermissionApprovalRequired()
        TaskStateMachine.pauseForRuntimePermission(task, modelContext: modelContext)
        if let persist { try persist() }
        else {
            try WorkspacePersistenceCoordinator.saveAndAutoExportOrThrow(workspace: task.workspace, modelContext: modelContext,
                taskID: task.id, auditFields: ["operation": "permission_blocking_outcome"])
        }
        return true
    }

    static func approvedPlanResumeGuidance(executionRequestID: UUID?, task: AgentTask,
                                          modelContext: ModelContext) -> String {
        guard let id = executionRequestID,
              let request = try? TaskTurnRequestRepository.request(id: id, in: modelContext),
              let event = task.events.first(where: { $0.id == request.sourceEventID }),
              event.type == TaskEventTypes.ExecutionRequest.permissionResume.rawValue,
              let message = ExecutionRequestSubmissionService.decodeSourcePayload(event)?.message else { return "" }
        return "\n\nPermission continuation guidance:\n" + message
    }

    static func legacyResumeMessage(_ message: String, task: AgentTask, payload: String) -> String {
        let cutoff = task.events.filter { $0.payload == payload }.map(\.timestamp).max() ?? .distantFuture
        let user = task.events.filter { $0.type == "user.message" && $0.timestamp <= cutoff }
            .sorted { $0.timestamp > $1.timestamp }
            .first { !TaskContextStateManager.isGeneratedResumeInstruction($0.payload) }
        return message + "\n\nOriginal blocked user request: \(user?.payload ?? task.goal)\n\n"
            + "Continue by answering that request now. Do not answer an earlier turn or the approval notice itself."
    }

    static func resumeMessage(_ message: String, binding: PermissionApprovalContinuation) -> String {
        message + "\n\nOriginal blocked user request: \(binding.originalUserRequest)\n\n"
            + "Continue by answering that request now. Do not answer an earlier turn or the approval notice itself. "
            + "Inspect existing results before retrying actions; do not repeat completed external changes."
    }
}
