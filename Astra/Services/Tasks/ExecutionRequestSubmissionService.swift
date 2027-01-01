import Foundation
import SwiftData
import ASTRACore
import ASTRAModels
import ASTRAPersistence

enum TaskExecutionLaunchMode: String, Codable, Sendable {
    case initial
    case continuation
    case approvedPlan = "approved_plan"
}

/// Typed source metadata for non-user-authored execution requests. User chat
/// keeps its append-only `user.message` event as the source of truth; internal
/// launches use this envelope so recovery never depends on an in-memory closure.
struct TaskExecutionSourcePayloadV1: Codable, Equatable, Sendable {
    let version: Int
    let launchMode: TaskExecutionLaunchMode
    let message: String?
    let planID: UUID?
    let planSnapshot: TaskPlanPayload?
    let planExecutionModeRawValue: String?
    let scheduleID: UUID?
    let sourceTaskID: UUID?
    let executionPolicyOverride: TaskExecutionPolicyOverrideV1?
    let permissionContinuation: PermissionApprovalContinuation?
    let permissionApprovalID: String?

    init(
        launchMode: TaskExecutionLaunchMode,
        message: String? = nil,
        plan: TaskPlanPayload? = nil,
        planExecutionMode: TaskPlanExecutionMode? = nil,
        scheduleID: UUID? = nil,
        sourceTaskID: UUID? = nil,
        executionPolicy: AgentRuntimeExecutionPolicy? = nil,
        permissionContinuation: PermissionApprovalContinuation? = nil,
        permissionApprovalID: String? = nil
    ) {
        version = 1
        self.launchMode = launchMode
        self.message = message
        self.planID = plan?.planID
        self.planSnapshot = plan
        self.planExecutionModeRawValue = planExecutionMode?.rawValue
        self.scheduleID = scheduleID
        self.sourceTaskID = sourceTaskID
        self.executionPolicyOverride = executionPolicy.map(TaskExecutionPolicyOverrideV1.init)
        self.permissionContinuation = permissionContinuation
        self.permissionApprovalID = permissionApprovalID
    }

    var planExecutionMode: TaskPlanExecutionMode? {
        planExecutionModeRawValue.flatMap(TaskPlanExecutionMode.init(rawValue:))
    }
}

struct TaskExecutionPolicyOverrideV1: Codable, Equatable, Sendable {
    let permissionPolicyRawValue: String?
    let allowedTools: [String]?
    let permissionGrants: [PermissionGrant]?
    let providerRender: ProviderPolicyRender?

    init(_ policy: AgentRuntimeExecutionPolicy) {
        permissionPolicyRawValue = policy.permissionPolicyOverride?.rawValue
        allowedTools = policy.allowedToolsOverride
        permissionGrants = policy.permissionGrantsOverride
        providerRender = policy.providerRenderOverride
    }

    var executionPolicy: AgentRuntimeExecutionPolicy {
        AgentRuntimeExecutionPolicy(
            permissionPolicyOverride: permissionPolicyRawValue.flatMap(PermissionPolicy.init(rawValue:)),
            allowedToolsOverride: allowedTools,
            permissionGrantsOverride: permissionGrants,
            providerRenderOverride: providerRender
        )
    }
}

/// The single durable submission boundary for provider-bound task execution.
/// It persists a typed source event and immutable V16 request snapshot in one
/// save. Starting provider work is deliberately a separate queue signal that
/// callers may issue only after this API succeeds.
@MainActor
enum ExecutionRequestSubmissionService {
    enum PlanTaskMutation {
        case newTask(title: String, goal: String, runtimeExplicitlySelected: Bool)
        case existingTask
    }
    struct Submission: Equatable {
        let requestID: UUID
        let eventID: UUID
        let sequence: Int
    }

    enum SubmissionError: Error, Equatable {
        case emptySource
        case persistenceFailed(String)
        case workspaceArchived
    }

    /// `attachmentPaths` are the files the message's `Attached files:` block
    /// lists; they are also saved as its typed `user.attachments` record.
    static func submitFollowUp(
        message: String,
        attachmentPaths: [String] = [],
        for task: AgentTask,
        into modelContext: ModelContext,
        at date: Date = Date()
    ) -> Result<Submission, SubmissionError> {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .failure(.emptySource) }
        return submit(
            kind: .followUp,
            sourceEventType: TaskEventTypes.Conversation.userMessage.rawValue,
            sourcePayload: trimmed,
            acceptedTurn: trimmed,
            attachmentPaths: attachmentPaths,
            task: task,
            modelContext: modelContext,
            at: date
        )
    }

    static func submitInitial(
        for task: AgentTask,
        into modelContext: ModelContext,
        at date: Date = Date()
    ) -> Result<Submission, SubmissionError> {
        return submitInternal(
            kind: .initial,
            eventType: TaskEventTypes.ExecutionRequest.initial.rawValue,
            payload: TaskExecutionSourcePayloadV1(launchMode: .initial),
            task: task,
            modelContext: modelContext,
            at: date
        )
    }

    static func submitRetry(
        message: String?,
        continuation: Bool,
        for task: AgentTask,
        into modelContext: ModelContext,
        at date: Date = Date(),
        prepare: () -> Void = {},
        rollback: () -> Void = {}
    ) -> Result<Submission, SubmissionError> {
        submitInternal(
            kind: .retry,
            eventType: TaskEventTypes.ExecutionRequest.retry.rawValue,
            payload: TaskExecutionSourcePayloadV1(
                launchMode: continuation ? .continuation : .initial,
                message: message
            ),
            task: task,
            modelContext: modelContext,
            at: date,
            prepare: prepare,
            rollback: rollback
        )
    }

    static func submitResume(
        message: String,
        for task: AgentTask,
        into modelContext: ModelContext,
        at date: Date = Date(),
        prepare: () -> Void = {},
        rollback: () -> Void = {}
    ) -> Result<Submission, SubmissionError> {
        submitInternal(
            kind: .followUp,
            eventType: TaskEventTypes.ExecutionRequest.resume.rawValue,
            payload: TaskExecutionSourcePayloadV1(launchMode: .continuation, message: message),
            task: task,
            modelContext: modelContext,
            at: date,
            prepare: prepare,
            rollback: rollback
        )
    }

    static func submitPermissionResume(
        message: String,
        executionPolicy: AgentRuntimeExecutionPolicy,
        for task: AgentTask,
        into modelContext: ModelContext,
        at date: Date = Date(),
        continuation: PermissionApprovalContinuation? = nil,
        approvalID: String? = nil,
        persist: (() throws -> Void)? = nil,
        prepare: () -> Void = {},
        rollback: () -> Void = {}
    ) -> Result<Submission, SubmissionError> {
        if let approvalID {
            do {
                if let existing = try TaskTurnRequestRepository.requests(for: task, in: modelContext).first(where: { request in
                    task.events.first(where: { $0.id == request.sourceEventID })
                        .flatMap(decodeSourcePayload)?.permissionApprovalID == approvalID
                }) {
                    return .success(Submission(requestID: existing.id, eventID: existing.sourceEventID, sequence: existing.sequence))
                }
            } catch { return .failure(.persistenceFailed(String(describing: type(of: error)))) }
        }
        let origin: TaskExecutionSourcePayloadV1?
        do {
            let request = try continuation.flatMap { binding in
                try TaskTurnRequestRepository.origin(for: task, runID: binding.runID, in: modelContext)
            }
            origin = request.flatMap { request in task.events.first { $0.id == request.sourceEventID } }
                .flatMap(decodeSourcePayload)
            if request?.kind == .planStep,
               origin?.launchMode != .approvedPlan || origin?.planSnapshot == nil || origin?.planExecutionMode == nil {
                return .failure(.emptySource)
            }
        } catch { return .failure(.persistenceFailed(String(describing: type(of: error)))) }
        let resumesPlan = origin?.launchMode == .approvedPlan
        return submitInternal(
            kind: resumesPlan ? .planStep : .followUp,
            eventType: TaskEventTypes.ExecutionRequest.permissionResume.rawValue,
            payload: TaskExecutionSourcePayloadV1(
                launchMode: resumesPlan ? .approvedPlan : .continuation,
                message: message,
                plan: resumesPlan ? origin?.planSnapshot : nil,
                planExecutionMode: resumesPlan ? origin?.planExecutionMode : nil,
                executionPolicy: executionPolicy,
                permissionContinuation: continuation,
                permissionApprovalID: approvalID
            ),
            task: task,
            modelContext: modelContext,
            at: date,
            persist: persist,
            prepare: {
                prepare()
                if resumesPlan { TaskStateMachine.enqueueApprovedPlanRun(task, modelContext: modelContext) }
            },
            rollback: rollback
        )
    }

    static func submitScheduled(
        scheduleID: UUID,
        for task: AgentTask,
        into modelContext: ModelContext,
        at date: Date = Date(),
        persist: (() throws -> Void)? = nil,
        prepare: () -> Void = {},
        rollback: () -> Void = {}
    ) -> Result<Submission, SubmissionError> {
        submitInternal(
            kind: .scheduled,
            eventType: TaskEventTypes.ExecutionRequest.scheduled.rawValue,
            payload: TaskExecutionSourcePayloadV1(launchMode: .initial, scheduleID: scheduleID),
            task: task,
            modelContext: modelContext,
            at: date,
            persist: persist,
            prepare: prepare,
            rollback: rollback
        )
    }

    static func submitChained(
        sourceTaskID: UUID,
        for task: AgentTask,
        into modelContext: ModelContext,
        at date: Date = Date()
    ) -> Result<Submission, SubmissionError> {
        submitInternal(
            kind: .initial,
            eventType: TaskEventTypes.ExecutionRequest.chained.rawValue,
            payload: TaskExecutionSourcePayloadV1(launchMode: .initial, sourceTaskID: sourceTaskID),
            task: task,
            modelContext: modelContext,
            at: date
        )
    }

    static func submitPlan(
        plan: TaskPlanPayload,
        mode: TaskPlanExecutionMode,
        mutation: PlanTaskMutation,
        for task: AgentTask,
        into modelContext: ModelContext,
        at date: Date = Date(),
        recordAdditionalPolicy: () -> Void = {}
    ) -> Result<Submission, SubmissionError> {
        let stateSnapshot = TaskStateMachine.snapshot(task)
        let previousUpdatedAt = task.updatedAt
        let previousUnreadAt = task.unreadAt
        let previousTitle = task.title
        let previousGoal = task.goal
        let previousRuntimeExplicitlySelected = task.runtimeExplicitlySelected
        let previousEvents = TaskHistoryRead.Mark(task)
        return submitInternal(
            kind: .planStep,
            eventType: TaskEventTypes.ExecutionRequest.planStep.rawValue,
            payload: TaskExecutionSourcePayloadV1(
                launchMode: .approvedPlan,
                plan: plan,
                planExecutionMode: mode
            ),
            task: task,
            modelContext: modelContext,
            at: date,
            prepare: {
                recordAdditionalPolicy()
                TaskPlanService.recordApproved(plan, task: task, modelContext: modelContext)
                switch mutation {
                case .newTask(let title, let goal, let runtimeExplicitlySelected):
                    task.title = title
                    task.goal = goal
                    task.runtimeExplicitlySelected = runtimeExplicitlySelected
                    TaskStateMachine.enqueueFromChatSubmission(task, modelContext: modelContext)
                case .existingTask:
                    TaskStateMachine.enqueueApprovedPlanRun(task, modelContext: modelContext)
                }
            },
            rollback: {
                TaskStateMachine.restoreExecutionSubmissionFailure(
                    task,
                    snapshot: stateSnapshot,
                    modelContext: modelContext,
                    at: previousUpdatedAt
                )
                task.updatedAt = previousUpdatedAt
                task.unreadAt = previousUnreadAt
                task.title = previousTitle
                task.goal = previousGoal
                task.runtimeExplicitlySelected = previousRuntimeExplicitlySelected
                for event in previousEvents.added(to: task) {
                    modelContext.delete(event)
                }
            }
        )
    }

    /// Whose words a request's source text carries.
    ///
    /// Resume envelopes carry prose ASTRA wrote to restart an interrupted turn,
    /// not a new instruction from the user. Deriving this from the event type in
    /// one place keeps the durable submission path and TaskQueue's legacy
    /// request-recovery path from disagreeing, and means a future submit* entry
    /// point cannot forget to classify itself.
    static func authorship(forSourceEventType eventType: String) -> TaskTurnAuthorship {
        switch eventType {
        case TaskEventTypes.ExecutionRequest.resume.rawValue,
             TaskEventTypes.ExecutionRequest.permissionResume.rawValue:
            return .generatedContinuation
        default:
            return .user
        }
    }

    nonisolated static func decodeSourcePayload(_ event: some TaskEventValue) -> TaskExecutionSourcePayloadV1? {
        guard [
            TaskEventTypes.ExecutionRequest.initial,
            TaskEventTypes.ExecutionRequest.retry,
            TaskEventTypes.ExecutionRequest.resume,
            TaskEventTypes.ExecutionRequest.scheduled,
            TaskEventTypes.ExecutionRequest.planStep,
            TaskEventTypes.ExecutionRequest.chained,
            TaskEventTypes.ExecutionRequest.permissionResume
        ].contains(where: { $0.rawValue == event.type }) else {
            // User-authored conversation payloads are intentionally opaque.
            // A user message that happens to be valid envelope JSON must never
            // gain the authority of an internal execution request.
            return nil
        }
        guard let data = event.payload.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(TaskExecutionSourcePayloadV1.self, from: data)
    }

    private static func submitInternal(
        kind: TaskExecutionRequestKind,
        eventType: String,
        payload: TaskExecutionSourcePayloadV1,
        task: AgentTask,
        modelContext: ModelContext,
        at date: Date,
        persist: (() throws -> Void)? = nil,
        prepare: () -> Void = {},
        rollback: () -> Void = {}
    ) -> Result<Submission, SubmissionError> {
        guard let data = try? JSONEncoder().encode(payload),
              let encoded = String(data: data, encoding: .utf8) else {
            return .failure(.persistenceFailed("source_encoding_failed"))
        }
        return submit(
            kind: kind,
            sourceEventType: eventType,
            sourcePayload: encoded,
            acceptedTurn: payload.message,
            approvedPlan: payload.planSnapshot,
            permissionContinuation: payload.permissionContinuation,
            task: task,
            modelContext: modelContext,
            at: date,
            persist: persist,
            prepare: prepare,
            rollback: rollback
        )
    }

    private static func submit(
        kind: TaskExecutionRequestKind,
        sourceEventType: String,
        sourcePayload: String,
        acceptedTurn: String? = nil,
        approvedPlan: TaskPlanPayload? = nil,
        permissionContinuation: PermissionApprovalContinuation? = nil,
        attachmentPaths: [String] = [],
        task: AgentTask,
        modelContext: ModelContext,
        at date: Date,
        persist: (() throws -> Void)? = nil,
        prepare: () -> Void = {},
        rollback: () -> Void = {}
    ) -> Result<Submission, SubmissionError> {
        guard !WorkspaceArchiveGate.refuses(task) else {
            AppLogger.audit(.workerBlocked, category: "Queue", taskID: task.id, fields: [
                "reason": WorkspaceArchiveGate.refusalReason, "kind": kind.rawValue
            ], level: .warning)
            return .failure(.workspaceArchived)
        }
        let nextSequence: Int
        let origin: TaskTurnRequest?
        let originSnapshot: AgentTaskLaunchSnapshot?
        do {
            // Capture a permanent identity before accepting a durable request.
            // Existing tasks take no extra save; a new unsaved draft is saved
            // before preparation, source events or admission side effects.
            if task.persistentModelID.storeIdentifier == nil {
                try WorkspacePersistenceCoordinator.saveWithoutAutoExportOrThrow(
                    workspace: task.workspace, modelContext: modelContext, taskID: task.id,
                    auditFields: ["operation": "persist_submission_task_owner"])
            }
            nextSequence = try TaskTurnRequestRepository.nextSequence(for: task, in: modelContext)
            origin = try permissionContinuation.flatMap { binding in
                try TaskTurnRequestRepository.origin(for: task, runID: binding.runID, in: modelContext)
            }
            originSnapshot = origin.flatMap { TaskExecutionLaunchSnapshotApplicator.snapshot(request: $0, from: task) }
            // Legacy requests have no snapshot. An existing but unreadable
            // snapshot must never turn into today's mutable launch settings.
            if origin?.hasLegacyExecutionPolicy == false, originSnapshot == nil { return .failure(.emptySource) }
        } catch {
            return .failure(.persistenceFailed(String(describing: type(of: error))))
        }

        prepare()
        let event = TaskEvent(task: task, type: sourceEventType, payload: sourcePayload)
        event.timestamp = date
        let attachmentsEvent = TaskEvent.attachmentsEvent(for: event, paths: attachmentPaths)
        let turnIntentSnapshot = permissionContinuation.map {
            TaskPermissionContinuation.turnIntent($0, task: task, sourceEventID: event.id, modelContext: modelContext)
        } ?? TaskTurnIntentResolver.capture(
            for: task,
            sourceEventID: event.id,
            acceptedTurn: acceptedTurn,
            includeTaskInputs: kind == .initial || kind == .scheduled,
            authorship: authorship(forSourceEventType: sourceEventType)
        )
        // What the launch mounts read-only for this request: its attachments,
        // and sandbox paths approved for its retry.
        let requestInputPaths = attachmentPaths + TaskLaunchResourceResolver.approvedSandboxReadablePaths(
            from: decodeSourcePayload(event)?.executionPolicyOverride?.permissionGrants ?? [],
            homeDirectoryPath: FileManager.default.homeDirectoryForCurrentUser.path
        )
        let request = TaskTurnRequest(
            task: task,
            messageEventID: event.id,
            sequence: nextSequence,
            kind: kind,
            resourceClaims: TaskExecutionResourceClaimResolver.claims(
                for: task,
                acceptedTurn: acceptedTurn,
                approvedPlan: approvedPlan,
                readOnlyInputPaths: requestInputPaths
            ),
            turnIntentSnapshot: turnIntentSnapshot,
            pluginDefinitions: TaskExecutionLaunchSnapshotApplicator.pluginDefinitions(for: task),
            accountInventory: TaskExecutionLaunchSnapshotApplicator.accountInventory(for: task),
            submittedAt: date
        )
        if let origin, let snapshot = originSnapshot {
            let projection = DetachedLaunchProjection(snapshot, from: task)
            defer { withExtendedLifetime(projection) {} }
            let frozenTask = projection.task
            // Task authority can grow through this approval; execution settings
            // remain those the originating turn actually accepted.
            frozenTask.runtimePermissionGrantsJSON = task.runtimePermissionGrantsJSON
            request.runtimeIDSnapshot = origin.runtimeIDSnapshot
            request.modelSnapshot = origin.modelSnapshot
            request.tokenBudgetSnapshot = origin.tokenBudgetSnapshot
            request.executionPolicySnapshotJSON = TaskEvent.payloadString(TaskExecutionPolicySnapshotV1(
                task: frozenTask, turnIntentSnapshot: turnIntentSnapshot,
                pluginDefinitions: TaskExecutionLaunchSnapshotApplicator.pluginDefinitions(for: frozenTask),
                accountInventory: TaskExecutionLaunchSnapshotApplicator.accountInventory(for: frozenTask)))
            request.resourceClaimsJSON = TaskExecutionResourceClaimResolver.mergingInputClaims(
                into: origin, for: frozenTask, readOnlyInputPaths: requestInputPaths)
        }
        if let binding = permissionContinuation, let run = task.runs.first(where: { $0.id == binding.runID }),
           let runtime = run.runtimeID, AgentRuntimeID(rawValue: runtime) != nil {
            request.runtimeIDSnapshot = runtime
            if let json = run.providerLaunchSignatureJSON,
               let signature = try? JSONDecoder().decode(ProviderLaunchSignaturePayload.self, from: Data(json.utf8)),
               signature.runtimeID == runtime { request.modelSnapshot = signature.model }
        }
        modelContext.insert(event)
        modelContext.insert(request)
        if let attachmentsEvent { modelContext.insert(attachmentsEvent) }

        let auditFields = [
            "operation": "execution_request_submission",
            "request_id": request.id.uuidString,
            "request_kind": kind.rawValue
        ]
        do {
            if let persist {
                try persist()
            } else if task.status == .running {
                try WorkspacePersistenceCoordinator.saveWithoutAutoExportOrThrow(
                    workspace: task.workspace,
                    modelContext: modelContext,
                    taskID: task.id,
                    auditFields: auditFields
                )
            } else {
                try WorkspacePersistenceCoordinator.saveAndAutoExportOrThrow(
                    workspace: task.workspace,
                    modelContext: modelContext,
                    taskID: task.id,
                    auditFields: auditFields
                )
            }
        } catch {
            modelContext.delete(request)
            modelContext.delete(event)
            if let attachmentsEvent { modelContext.delete(attachmentsEvent) }
            rollback()
            return .failure(.persistenceFailed(String(describing: type(of: error))))
        }

        TaskEventInsertionService.publishInsertion(for: event)
        if let attachmentsEvent { TaskEventInsertionService.publishInsertion(for: attachmentsEvent) }
        TaskThreadChangeNotifier.post(taskID: task.id, source: "execution_request_submitted")
        return .success(Submission(requestID: request.id, eventID: event.id, sequence: nextSequence))
    }

}
