import Foundation
import os
import SwiftData
import ASTRACore
import ASTRAModels
import ASTRAPersistence

@Observable
final class AgentRuntimeWorker {
    private(set) var isRunning = false
    private var cancellationRequested = false { didSet { stopRequested.withLock { $0 = cancellationRequested } } }
    private let stopRequested = OSAllocatedUnfairLock(initialState: false) // read off the main actor
    private var currentExecutionOwner: RuntimeExecutionOwner?
    private var providerWait: RuntimeProviderWait?
    private(set) var requiresReplacement = false
    @MainActor var cancellationGeneration: UUID? { currentExecutionOwner?.record.ownerID }

    @MainActor
    func retireCancelledExecution(generation: UUID) -> Bool {
        guard cancellationRequested, let providerWait, providerWait.retire(generation: generation) else { return false }
        requiresReplacement = true
        processRunner.cancel()
        return true
    }

    func copyConfiguration(to other: AgentRuntimeWorker) {
        other.runtimeConfiguration = runtimeConfiguration
        other.defaultAgentPolicyLevelRaw = defaultAgentPolicyLevelRaw
        other.timeoutSeconds = timeoutSeconds
        other.maxRunSeconds = maxRunSeconds
        other.validationModel = validationModel
        other.skipPermissions = skipPermissions
        other.permissionPolicy = permissionPolicy
        other.liveApprovalsEnabled = liveApprovalsEnabled
        other.runtimeReadinessService = runtimeReadinessService
        other.supervisionEnabled = supervisionEnabled
        other.supervisionInvestigatorOverride = supervisionInvestigatorOverride
        other.budgetEnforcementModeOverride = budgetEnforcementModeOverride
        other.providerSessionStoreHome = providerSessionStoreHome
    }
    private var capabilityPreparationTask: Task<CopilotCLICapabilities, Error>?
    var antigravityLaunchPreparation: AntigravityLaunchPreparation
    private var runtimeConfiguration = AgentRuntimeConfiguration()
    private let processRunner: any AgentRuntimeProcessRunning
    var supervisionEnabled = true
    var supervisionInvestigatorOverride: RuntimeSupervisionSession.Investigator?
    private let providerSettingsSnapshotProvider: () -> ProviderSettingsSnapshot
    private let executionRequestReader: RuntimeExecutionAdmission.RequestReader
    var budgetEnforcementModeOverride: BudgetEnforcementMode?
    var permissionPromotionPersistence: (() throws -> Void)?
    /// Home directory in which provider session stores are looked up before a
    /// native resume. Tests point it at a scratch directory.
    var providerSessionStoreHome = FileManager.default.homeDirectoryForCurrentUser.path

    private var currentBudgetEnforcementMode: BudgetEnforcementMode {
        budgetEnforcementModeOverride ?? .configuredDefault
    }

    /// Path to the Claude CLI. Auto-detected or set manually.
    var claudePath: String {
        get { runtimeConfiguration.claudePath }
        set { runtimeConfiguration.claudePath = newValue }
    }

    var copilotPath: String {
        get { runtimeConfiguration.copilotPath }
        set { runtimeConfiguration.copilotPath = newValue }
    }

    var copilotHome: String {
        get { runtimeConfiguration.copilotHome }
        set { runtimeConfiguration.copilotHome = newValue }
    }

    func setExecutablePath(_ path: String, for runtime: AgentRuntimeID) {
        runtimeConfiguration.setExecutablePath(path, for: runtime)
    }

    func executablePath(for runtime: AgentRuntimeID) -> String {
        runtimeConfiguration.executablePath(for: runtime)
    }

    func setHomeDirectory(_ path: String, for runtime: AgentRuntimeID) {
        runtimeConfiguration.setHomeDirectory(path, for: runtime)
    }

    func homeDirectory(for runtime: AgentRuntimeID) -> String {
        runtimeConfiguration.homeDirectory(for: runtime)
    }

    func setProviderSettings(_ settings: AgentRuntimeProviderSettings) {
        runtimeConfiguration.setProviderSettings(settings)
    }

    var defaultRuntimeID: AgentRuntimeID {
        get { runtimeConfiguration.defaultRuntimeID }
        set { runtimeConfiguration.defaultRuntimeID = newValue }
    }

    var defaultAgentPolicyLevelRaw: String = AgentPolicyLevel.review.rawValue
    @MainActor init(
        processRunner: any AgentRuntimeProcessRunning = AgentRuntimeProcessRunner(),
        antigravityLaunchPreparation: AntigravityLaunchPreparation? = nil,
        providerSettingsSnapshotProvider: @escaping () -> ProviderSettingsSnapshot = {
            RuntimeSettingsSnapshotStore.providerSnapshot()
        },
        executionRequestReader: @escaping RuntimeExecutionAdmission.RequestReader = {
            try TaskTurnRequestRepository.request(id: $0, in: $1)
        }
    ) {
        self.processRunner = processRunner
        self.antigravityLaunchPreparation = antigravityLaunchPreparation ?? AntigravityLaunchPreparation()
        self.providerSettingsSnapshotProvider = providerSettingsSnapshotProvider
        self.executionRequestReader = executionRequestReader
        AppLogger.audit(.workerStarted, category: "Worker", fields: [
            "phase": "initialized",
            "default_runtime": defaultRuntimeID.rawValue,
            "provider_path_configured": String(!runtimeConfiguration.executablePath(for: defaultRuntimeID).isEmpty)
        ], level: .debug)
    }

    /// Execute a task with its configured agent runtime.
    @discardableResult
    @MainActor
    func execute(
        task: AgentTask,
        modelContext: ModelContext,
        promptOverride: String? = nil,
        startEventPayload: String? = nil,
        existingStartEventID: UUID? = nil,
        executionRequestID: UUID? = nil,
        executionPolicy: AgentRuntimeExecutionPolicy = .default,
        approvedPlan: RuntimeTurnSettlementService.ApprovedPlan? = nil,
        retainIsolationAfterExecution: Bool = false,
        onEvent: @escaping (ParsedEvent) -> Void
    ) async -> AgentRuntimeExecutionContext? {
        let launchProjection = executionPolicy.launchSnapshot.map { DetachedLaunchProjection($0, from: task) }
        defer { withExtendedLifetime(launchProjection) {} }
        let launchTask = launchProjection?.task ?? task
        let selectedRuntime = runtimeConfiguration.selectedRuntime(for: launchTask)
        var executionContext: AgentRuntimeExecutionContext?
        await executeRuntimeSession(
            task: task,
            launchTask: launchTask,
            launchProjection: launchProjection,
            modelContext: modelContext,
            selectedRuntime: selectedRuntime,
            onEvent: onEvent,
            promptOverride: promptOverride,
            startEventPayload: startEventPayload,
            existingStartEventID: existingStartEventID,
            turnRequestID: executionRequestID,
            auditPhase: "run",
            recordingMode: .initial,
            executionPolicy: executionPolicy,
            approvedPlan: approvedPlan,
            retainIsolationAfterExecution: retainIsolationAfterExecution,
            onExecutionContext: { executionContext = $0 }
        )
        return executionContext
    }

    @MainActor
    func executeApprovedPlan(
        task: AgentTask,
        plan: TaskPlanPayload,
        mode: TaskPlanExecutionMode = .fullPlan,
        existingStartEventID: UUID? = nil,
        executionRequestID: UUID? = nil,
        modelContext: ModelContext,
        executionPolicy: AgentRuntimeExecutionPolicy = .default,
        onEvent: @escaping (ParsedEvent) -> Void
    ) async {
        let launchProjection = executionPolicy.launchSnapshot.map { DetachedLaunchProjection($0, from: task) }
        defer { withExtendedLifetime(launchProjection) {} }
        let launchTask = launchProjection?.task ?? task
        let currentPlan = TaskPlanService.reconstruct(for: task).plan ?? plan
        let request: TaskTurnRequest?
        do {
            request = try RuntimeExecutionAdmission.readSubmittedRequest(id: executionRequestID,
                task: task, context: modelContext, read: executionRequestReader)
        } catch {
            RuntimeExecutionAdmission.rejectRequest(error, task: task, context: modelContext)
            return
        }
        let executionWorkspaceAccess = executionPolicy.workspaceAccessOverride
            ?? TaskExecutionResourceClaimResolver.workspaceAccess(for: request)
        guard RuntimeWorkspaceConsultationGate.validate(task: task, launchTask: launchTask, request: request,
            workspaceAccess: executionWorkspaceAccess,
            approvedPlan: currentPlan, modelContext: modelContext) else { return }
        let approvedStep = mode == .nextStep ? TaskPlanService.nextExecutableStep(in: currentPlan) : nil
        if mode == .nextStep, approvedStep == nil {
            let admission: RuntimeExecutionOwner.SettlementAdmission
            if let lastRun = task.runs.max(by: { $0.startedAt < $1.startedAt }) {
                admission = RuntimeExecutionOwner.acquireSettlement(task: task, run: lastRun, context: modelContext,
                    resourceClaims: executionPolicy.admittedResourceClaims)
            } else {
                guard let owner = RuntimeExecutionOwner.acquire(task: task, context: modelContext,
                    maxRunSeconds: maxRunSeconds, newUserTurn: true, launchTask: launchTask,
                    resourceClaims: executionPolicy.admittedResourceClaims) else { return }
                admission = .acquired(owner)
            }
            if admission.mustDefer { return }
            defer { withExtendedLifetime(admission) {} }
            guard let owner = admission.owner else {
                RuntimeExecutionOwner.report("Final plan validation is blocked until the previous execution can be verified.",
                    task: task, context: modelContext, pause: true)
                return
            }
            guard !isRunning, !requiresReplacement else { owner.finish(); return }
            currentExecutionOwner = owner
            isRunning = true
            cancellationRequested = false
            defer { owner.settlementScope = nil; owner.finish(); currentExecutionOwner = nil; isRunning = false }
            await RuntimeFinalPlanSettlement.validate(task: task, plan: currentPlan, owner: owner,
                validationAdmission: .currentTurn(request: request, launchTask: launchTask, workspaceAccess: executionWorkspaceAccess),
                sandboxEnforcementSnapshot: executionPolicy.sandboxEnforcementSnapshot,
                modelContext: modelContext, verifierRuntime: utilityRuntimeConfiguration(for: .verifier, task: task,
                    fallbackRuntime: runtimeConfiguration.selectedRuntime(for: launchTask),
                    preferredModel: validationModel, modelContext: modelContext))
            return
        }

        guard TaskExecutionArtifactPreparer.prepareTaskOutputArtifacts(
            task: task,
            plan: currentPlan,
            step: approvedStep,
            modelContext: modelContext,
            phase: "approved_plan"
        ) else {
            TaskPlanService.recordExecutionFailed(
                planID: currentPlan.planID,
                task: task,
                modelContext: modelContext,
                reason: "artifact_preflight_failed"
            )
            // The task was admitted to `.running` before this preflight (see
            // TaskQueue approved-plan admission). Without a terminal transition
            // here the queue removes the worker and the task is stranded Running
            // forever with no way to retry from the UI. Fail it so it becomes
            // actionable again, mirroring the completion path above.
            TaskStateMachine.failFromRuntime(task, modelContext: modelContext)
            WorkspacePersistenceCoordinator.saveAndAutoExport(workspace: task.workspace, modelContext: modelContext)
            return
        }

        isRunning = true; cancellationRequested = false // held while the plan prompt's task folder is walked fresh, off main
        let folderWalk = await TaskOutputDiscovery.freshWalk(of: TaskWorkspaceAccess(task: launchTask).taskFolder) { [stopRequested] in stopRequested.withLock { $0 } }
        isRunning = false; guard !cancellationRequested, !task.isDeleted, task.modelContext != nil, task.status != .cancelled else { return ApprovedPlanLaunchStop.settle(task: task, request: request, modelContext: modelContext) } // Stopped meanwhile
        _ = TaskFolderInventory.whileReading(folderWalk) { TaskPlanService.recordExecutionStarted(planID: currentPlan.planID, task: task, modelContext: modelContext) } // its context save reads and re-stamps the walk
        let selectedRuntime = runtimeConfiguration.selectedRuntime(for: launchTask)
        AgentRuntimeLaunchRuntimeResolver.reconcilePersistedRuntime(
            task: launchTask, selectedRuntime: selectedRuntime, phase: "run")
        let planPrompt = TaskFolderInventory.whileReading(folderWalk) { approvedStep.map { AgentPromptBuilder.buildApprovedPlanStepExecutionPrompt(for: launchTask, plan: currentPlan, step: $0) }
            ?? AgentPromptBuilder.buildApprovedPlanExecutionPrompt(for: launchTask, plan: currentPlan) }
        let prompt = planPrompt + TaskPermissionContinuation.approvedPlanResumeGuidance(
            executionRequestID: executionRequestID, task: task, modelContext: modelContext)
        let runExecutionPolicy = Self.approvedPlanExecutionPolicy(
            runtime: selectedRuntime,
            currentPermissionPolicy: permissionPolicy,
            task: launchTask,
            plan: currentPlan,
            step: approvedStep
        )
        .addingRuntimePermissions(from: executionPolicy)
        .withLaunchSnapshot(executionPolicy.launchSnapshot)
        .withTurnIntentSnapshot(executionPolicy.turnIntentSnapshot)
        .withResourceAdmission(from: executionPolicy)
        let executionContext = await execute(
            task: task, modelContext: modelContext, promptOverride: prompt,
            startEventPayload: approvedStep.map { "Agent started approved plan step: \($0.title)" }
                ?? "Agent started executing approved plan: \(currentPlan.title)",
            existingStartEventID: existingStartEventID, executionRequestID: executionRequestID,
            executionPolicy: runExecutionPolicy,
            approvedPlan: .init(plan: currentPlan, step: approvedStep),
            retainIsolationAfterExecution: true, onEvent: onEvent)
        executionContext?.cleanup()
    }

    /// Continue an existing session with a follow-up message (HITL flow).
    @MainActor
    func continueSession(
        task: AgentTask,
        message: String, existingMessageEventID: UUID? = nil, turnRequestID: UUID? = nil,
        modelContext: ModelContext,
        executionPolicy: AgentRuntimeExecutionPolicy = .default,
        onEvent: @escaping (ParsedEvent) -> Void
    ) async {
        let launchProjection = executionPolicy.launchSnapshot.map { DetachedLaunchProjection($0, from: task) }
        defer { withExtendedLifetime(launchProjection) {} }
        let launchTask = launchProjection?.task ?? task
        let selectedRuntime = runtimeConfiguration.selectedRuntime(for: launchTask)
        await executeRuntimeSession(
            task: task,
            launchTask: launchTask,
            launchProjection: launchProjection,
            modelContext: modelContext,
            selectedRuntime: selectedRuntime,
            onEvent: onEvent,
            startEventType: "user.message",
            startEventPayload: message,
            existingStartEventID: existingMessageEventID,
            turnRequestID: turnRequestID,
            sessionMessage: message,
            auditPhase: "resume",
            recordingMode: .followUp,
            executionPolicy: executionPolicy
        )
    }
    @MainActor
    private func executeRuntimeSession(
        task: AgentTask,
        launchTask: AgentTask, launchProjection: DetachedLaunchProjection?,
        modelContext: ModelContext,
        selectedRuntime: AgentRuntimeID,
        onEvent: @escaping (ParsedEvent) -> Void,
        promptOverride: String? = nil,
        startEventType: String = "task.started",
        startEventPayload: String? = nil, existingStartEventID: UUID? = nil, turnRequestID: UUID? = nil,
        sessionMessage: String? = nil,
        auditPhase: RunPhase = .run,
        recordingMode: AgentRuntimeRecordingMode = .initial,
        executionPolicy: AgentRuntimeExecutionPolicy = .default,
        approvedPlan: RuntimeTurnSettlementService.ApprovedPlan? = nil,
        retainIsolationAfterExecution: Bool = false,
        onExecutionContext: ((AgentRuntimeExecutionContext) -> Void)? = nil
    ) async {
        var executionPolicy = executionPolicy.turnIntentSnapshot == nil
            ? executionPolicy.withTurnIntentSnapshot(TaskTurnIntentResolver.capture(
                for: launchTask,
                sourceEventID: existingStartEventID,
                acceptedTurn: sessionMessage ?? startEventPayload ?? launchTask.goal,
                includeTaskInputs: auditPhase == .run
            ))
            : executionPolicy
        var selectedRuntime = selectedRuntime
        var runtimeAdapter = AgentRuntimeAdapterRegistry.adapter(for: selectedRuntime)
        var launchSettings = runtimeAdapter.launchSettings(configuration: runtimeConfiguration)
        AppLogger.audit(.taskStarted, category: "Worker", taskID: task.id, fields: [
            "status": task.status.rawValue,
            "model": launchTask.model,
            "runtime": selectedRuntime.rawValue,
            "phase": auditPhase.rawValue,
            "workspace_id": task.workspace?.id.uuidString ?? "none"
        ])
        if auditPhase == .resume {
            AppLogger.audit(.taskResumed, category: "Worker", taskID: task.id, fields: [
                "mode": task.sessionId == nil ? "fresh_follow_up" : "session_follow_up",
                "runtime": selectedRuntime.rawValue,
                "message_length": String(sessionMessage?.count ?? 0),
                "prompt_chars": String(promptOverride?.count ?? 0),
                "history_run_count": String(task.runs.count),
                "history_output_chars": String(task.runs.reduce(0) { $0 + $1.output.count }),
                "has_session_id": String(task.hasProviderSession),
                "supports_native_continuation": String(runtimeAdapter.descriptor.supportsNativeContinuation),
                "uses_native_continuation": "pending",
                "continuation_mode": "pending_launch_signature",
                "native_session_prefix": task.sessionId.map { String($0.prefix(8)) } ?? "none",
                "workspace_id": task.workspace?.id.uuidString ?? "none"
            ])
        }
        guard !isRunning, !requiresReplacement else {
            AppLogger.audit(.workerBlocked, category: "Worker", taskID: task.id, fields: [
                "reason": "worker_already_running"
            ], level: .warning)
            return
        }
        let request: TaskTurnRequest?
        do {
            request = try RuntimeExecutionAdmission.readSubmittedRequest(id: turnRequestID,
                task: task, context: modelContext, read: executionRequestReader)
        } catch {
            RuntimeExecutionAdmission.rejectRequest(error, task: task, context: modelContext)
            return
        }
        let admission = RuntimeExecutionAdmission.resolve(request: request, task: task)
        guard let executionOwner = RuntimeExecutionOwner.acquire(task: task, context: modelContext,
            maxRunSeconds: maxRunSeconds, newUserTurn: admission.isNewUserTurn,
            newUserRequest: admission == .userInstruction, launchTask: launchTask, userRequest: request,
            resourceClaims: executionPolicy.admittedResourceClaims) else { return }
        currentExecutionOwner = executionOwner
        defer { RemoteWorkspaceJobLaunchPolicy.finish(taskID: executionOwner.record.taskID); executionOwner.finish(); currentExecutionOwner = nil }
        let wait = RuntimeProviderWait(owner: executionOwner)
        providerWait = wait
        defer { providerWait = nil }
        processRunner.configureExecutionOwner(executionOwner)
        defer { processRunner.configureExecutionOwner(nil) }
        let executionWorkspaceAccess = executionPolicy.workspaceAccessOverride
            ?? TaskExecutionResourceClaimResolver.workspaceAccess(for: request)
        let requiresWorkspaceConsultation = TaskWorkspaceConsultationPolicy.isRequired(by: request, task: launchTask)
        guard RuntimeWorkspaceConsultationGate.validate(task: task, launchTask: launchTask, request: request,
            workspaceAccess: executionWorkspaceAccess, approvedPlan: approvedPlan?.plan,
            modelContext: modelContext) else { return }
        // Reject competing owners before changing the live provider session or settings.
        AgentRuntimeLaunchRuntimeResolver.reconcilePersistedRuntime(
            task: launchTask, selectedRuntime: selectedRuntime, phase: auditPhase)
        alignTaskModelWithSelectedRuntime(launchTask, selectedRuntime: selectedRuntime, phase: auditPhase)
        clearMismatchedProviderSessionIfNeeded(for: task, selectedRuntime: selectedRuntime, phase: auditPhase)
        if auditPhase == .run { TaskCapabilitySnapshotter.refreshForFreshRun(task: launchTask) }
        guard AgentRuntimeStartAdmission.confirmRuntimeSessionStarted(
            task: task,
            modelContext: modelContext,
            auditPhase: auditPhase
        ) else {
            return
        }
        guard AgentRuntimeLaunchPreflight.prepareTaskFolderForLaunch(
            task,
            modelContext: modelContext,
            phase: auditPhase
        ) else {
            return
        }
        isRunning = true
        defer { isRunning = false }
        cancellationRequested = false
        // Settle executionEnvironmentSnapshotJSON before the hook scope and the
        // requirements read it, not the whole TaskRun: the resolver's own
        // DockerExecutionPlanner.resolveEnvironment fallback disagrees with
        // TaskRun.init's for historical tasks with no snapshot yet, so
        // resolving first risked stale requirements. An earlier version of
        // this fix constructed TaskRun itself early, which fixed that but
        // broke two other things that depend on TaskRun NOT existing yet at
        // this point: clearMismatchedProviderSessionIfNeeded's "latest run"
        // lookup (task.runs would include the new, not-yet-started run) and
        // run.providerSessionId (would capture task.sessionId before a
        // reroute clears it). Settling just the field TaskRun.init would
        // otherwise settle avoids both.
        if launchTask.executionEnvironmentSnapshotJSON == nil {
            launchTask.executionEnvironmentSnapshotJSON = ExecutionEnvironmentStore.encodeSnapshot(
                ExecutionEnvironmentStore.decode(launchTask.workspace?.activeExecutionEnvironmentJSON)
            )
        }

        let hooks = auditPhase == .run ? RuntimeTemplateHookScope(task: launchTask, path: TaskWorkspaceAccess(
            task: launchTask).codeWorkingDirectory, runtime: selectedRuntime, workspaceAccess: executionWorkspaceAccess,
            lease: executionPolicy.admittedResourceClaims) : nil
        defer { hooks?.restore() }

        await CodexMCPPolicyService.warmBeforeLaunch(configuration: runtimeConfiguration)
        await ShelfBrowserBridgeRegistry.shared.waitForGivenPage(of: ShelfBrowserOwner(launchTask))
        guard !cancellationRequested, !Task.isCancelled, task.status != .cancelled else {
            settlePrelaunchCancellation(task: task, modelContext: modelContext, request: request)
            return
        }
        if selectedRuntime == .copilotCLI {
            guard let capabilities = await prepareCopilotCapabilities(
                executablePath: launchSettings.executablePath, task: task, modelContext: modelContext, request: request
            ) else { return }
            executionPolicy.copilotCapabilityResolution = capabilities
        }
        guard !cancellationRequested, !Task.isCancelled, task.status != .cancelled else {
            settlePrelaunchCancellation(task: task, modelContext: modelContext, request: request)
            return
        }
        let runtimeResolution = AgentRuntimeLaunchRuntimeResolver.resolve(
            task: launchTask,
            requestedRuntime: selectedRuntime,
            runtimeConfiguration: runtimeConfiguration,
            promptOverride: promptOverride,
            startEventPayload: startEventPayload,
            sessionMessage: sessionMessage,
            phase: auditPhase,
            executionPolicy: executionPolicy,
            fallbackPermissionPolicy: skipPermissions ? .autonomous : permissionPolicy,
            defaultPolicyLevelRaw: defaultAgentPolicyLevelRaw,
            isHostControlBrokerAvailable: {
                processRunner.isHostControlBrokerAvailable()
            }
        )
        // Before the reroute is applied: a launch the gate stops must not
        // rewrite the task's runtime toward the provider it refused.
        let sensitiveDataBlock = RuntimeSensitiveDataLaunchGate.block(
            task: task, requestedRuntime: runtimeResolution.requestedRuntime, launchRuntime: runtimeResolution.runtime)
        let appliedRuntime = AgentRuntimeLaunchRuntimeResolver.apply(
            sensitiveDataBlock == nil ? runtimeResolution : runtimeResolution.withoutReroute,
            task: launchTask,
            phase: auditPhase,
            alignModel: { runtime in
                alignTaskModelWithSelectedRuntime(launchTask, selectedRuntime: runtime, phase: auditPhase)
            },
            clearMismatchedSession: { runtime in
                // Live task — see the note at the "run" phase call site.
                clearMismatchedProviderSessionIfNeeded(for: task, selectedRuntime: runtime, phase: auditPhase)
            }
        )
        if appliedRuntime.reroutedFrom != nil {
            selectedRuntime = appliedRuntime.runtime
            runtimeAdapter = AgentRuntimeAdapterRegistry.adapter(for: selectedRuntime)
            launchSettings = runtimeAdapter.launchSettings(configuration: runtimeConfiguration)
        }
        // Resolved from the binary this run will actually exec, then carried on
        // the policy so the prompt describes the same routes the launch
        // attaches. After the reroute, so it names the runtime that won rather
        // than the one that was asked for.
        let runtimeCapabilityProfile = AgentRuntimeCapabilityProfileService.profile(
            for: selectedRuntime,
            executablePath: launchSettings.executablePath,
            copilotCapabilities: executionPolicy.copilotCapabilities
        )
        executionPolicy = executionPolicy.withRuntimeCapabilityProfile(runtimeCapabilityProfile)

        executionOwner.restoreSession(for: selectedRuntime)
        let run = TaskRun(task: task)
        run.runtimeID = selectedRuntime.rawValue
        // A new attempt does not yet own the task's previous provider session.
        run.providerSessionId = nil
        modelContext.insert(run)
        do { try executionOwner.bind(run: run) }
        catch {
            run.status = .failed; run.completedAt = Date(); run.stopReason = "runtime_recovery_blocked"
            RuntimeExecutionOwner.report("Execution ownership could not be persisted. The provider was not started.", task: task, context: modelContext, pause: true)
            return
        }
        // Link the event to its run BEFORE the running-state save below, so
        // the same save durably persists both facts together. No later save
        // in this launch path is guaranteed to run before the provider
        // starts (e.g. a clean-workspace git baseline capture skips its own
        // save) — if the link were set only in memory here, a crash before
        // any later save would leave the durable user message permanently
        // detached from the run that answered it.
        let startPayload = startEventPayload ?? runtimeAdapter.defaultStartEventPayload(task: launchTask)
        let turnBegin: PersistedTurnRuntimeEventLinker.RuntimeBegin
        do {
            try PersistedTurnRuntimeEventLinker.link(eventID: existingStartEventID, to: run, for: task,
                fallbackType: startEventType, fallbackPayload: startPayload, in: modelContext)
            turnBegin = PersistedTurnRuntimeEventLinker.beginRuntime(requestID: turnRequestID, run: run, task: task, in: modelContext)
        } catch {
            AgentRuntimeLaunchPreflight.failLaunchForUnpersistedTurnState(run: run, task: task, modelContext: modelContext)
            turnBegin = .init(request: request, persisted: false)
        }
        var settlementHandled = false
        defer {
            if !settlementHandled {
                PersistedTurnRuntimeEventLinker.finishRuntime(request: turnBegin.request, run: run,
                    task: task, in: modelContext)
            }
        }
        // Unpersisted running state = provider-boundary abort (run already failed by beginRuntime).
        guard turnBegin.persisted else { return }
        executionPolicy.followsUpDeliveredRequest = TaskDeliverableExpectation.followsUpDeliveredRequest(run, in: task)
        AgentRuntimeLaunchRuntimeResolver.insertRerouteEventIfNeeded(
            appliedRuntime,
            task: task,
            run: run,
            modelContext: modelContext
        )

        let providerLaunchContextText = runtimeAdapter.connectorPreflightContextText(
            task: launchTask,
            promptOverride: promptOverride,
            startPayload: startPayload,
            sessionMessage: sessionMessage,
            phase: auditPhase
        )
        let launchPermissionPolicy = effectivePermissionPolicy(
            for: launchTask,
            selectedRuntime: selectedRuntime,
            executionPolicy: executionPolicy
        )
        let admittedCapabilitySnapshot = appliedRuntime.capabilityResolutionSnapshot
        if let sensitiveDataBlock {
            RuntimeSensitiveDataLaunchGate.record(sensitiveDataBlock, task: task, run: run, modelContext: modelContext, phase: auditPhase)
            isRunning = false
            return
        }
        if let block = appliedRuntime.launchBlock {
            AgentRuntimeCapabilityBlockRecorder.apply(
                block,
                runtime: selectedRuntime,
                task: task,
                run: run,
                modelContext: modelContext,
                phase: auditPhase,
                selectedRuntimeEvidence: appliedRuntime.selectedRuntimeEvidence
            )
            return
        }

        guard AgentRuntimeLaunchPreflight.preflightExecutableBeforeLaunch(
            task: task, run: run, adapter: runtimeAdapter,
            executablePath: launchSettings.executablePath,
            runtime: selectedRuntime.rawValue, modelContext: modelContext
        ) else {
            return
        }

        guard await AgentRuntimeLaunchPreflight.preflightRuntimeReadinessBeforeLaunch(
            task: task,
            run: run,
            modelContext: modelContext,
            phase: auditPhase,
            configuration: runtimeReadinessConfiguration(for: selectedRuntime),
            readinessService: runtimeReadinessService,
            verdictCache: launchReadinessCache
        ) else {
            return
        }
        if selectedRuntime == .antigravityCLI {
            // agy updates itself in place; ask again before its command is built.
            guard await RuntimePrelaunchCancellation.prepareAntigravity(antigravityLaunchPreparation,
                executablePath: launchSettings.executablePath,
                homeDirectory: launchSettings.homeDirectory,
                task: task, run: run, request: request, owner: executionOwner, context: modelContext) else { return }
        }
        guard !cancellationRequested, !Task.isCancelled, task.status != .cancelled else {
            settlePrelaunchCancellation(task: task, modelContext: modelContext, request: request)
            return
        }

        let capabilityPreflightCache = PreflightCache(checker: environmentHealthChecker)
        let capabilityWorkingDirectory = TaskWorkspaceAccess(task: launchTask).codeWorkingDirectory
        guard await AgentRuntimeConnectorPreflight.passed(
            task: task,
            run: run,
            modelContext: modelContext,
            phase: auditPhase,
            contextText: providerLaunchContextText,
            permissionPolicy: launchPermissionPolicy,
            executionPolicy: executionPolicy,
            capabilityResolutionSnapshot: admittedCapabilitySnapshot,
            precomputedRuntimeRequirements: appliedRuntime.requirements,
            runtimeConfiguration: runtimeConfiguration,
            preflightCache: capabilityPreflightCache,
            capabilityWorkingDirectory: capabilityWorkingDirectory,
            mcpDetectExecutable: mcpServerExecutableDetector,
            mcpIsExecutableFile: mcpServerExecutableIsResolvable,
            testingOverride: connectorPreflightTestingOverride
        ) else {
            return
        }
        // The connector gate may have just recorded a task grant: Auto allows a
        // connector without asking. The admitted snapshot predates it, so the
        // exposure is refreshed from the durable grants before anything is built
        // from it, or this launch would start without what the chat says was
        // allowed.
        let capabilityResolutionSnapshot = admittedCapabilitySnapshot.addingApprovedCredentialLabels(
            TaskRuntimePermissionGrants.approvedCredentialLabels(
                for: task,
                runtime: selectedRuntime,
                additionalGrants: executionPolicy.permissionGrantsOverride ?? []
            )
        )
        let githubRepositoryStatus = await capabilityPreflightCache.cachedStatus(
            for: CommonCLIPrerequisites.githubAuth,
            workingDirectory: capabilityWorkingDirectory
        )

        let sshPin = LaunchSSHConnectionSnapshot.pin(for: launchTask) // One read of the SSH connections for the whole launch.
        defer { LaunchSSHConnectionSnapshot.release(sshPin) }
        _ = AgentRuntimeLaunchPreflight.preflightRemoteWorkspaceBeforeLaunch(
            task: task,
            run: run,
            modelContext: modelContext,
            phase: auditPhase,
            runtime: selectedRuntime
        )

        let codeDir = TaskWorkspaceAccess(task: launchTask).codeWorkingDirectory; executionOwner.launchCheckout = codeDir
        if TaskExecutionResourceClaimResolver.hasWorkspacePathDrift(
            request: turnBegin.request, task: launchTask,
            lease: executionPolicy.admittedResourceClaims, workspaceAccess: executionWorkspaceAccess
        ) {
            let claimedPath = turnBegin.request?.resourceClaims.first {
                $0.kind == .workspace
            }?.key ?? "unknown"
            AppLogger.audit(.workerBlocked, category: "Worker", taskID: task.id, fields: [
                "reason": "execution_request_workspace_drift",
                "claimed_path": claimedPath,
                "live_path": codeDir
            ], level: .error)
            run.status = .failed
            run.completedAt = Date()
            run.typedStopReason = TaskRunStopReason.custom("execution_request_workspace_drift")
            TaskStateMachine.failFromRuntime(task, modelContext: modelContext, at: run.completedAt ?? Date())
            modelContext.insert(TaskEvent(
                task: task,
                eventType: TaskEventTypes.System.error,
                payload: "The task workspace changed after this run was submitted. Start a new run so ASTRA can acquire the correct workspace lock.",
                run: run
            ))
            return
        }
        var isDir: ObjCBool = false
        let workspaceExists = FileManager.default.fileExists(atPath: codeDir, isDirectory: &isDir) && isDir.boolValue
        if runtimeAdapter.shouldCheckWorkspaceDirectory(phase: auditPhase),
           !workspaceExists {
            AppLogger.audit(.taskFailed, category: "Worker", taskID: task.id, fields: [
                "reason": "workspace_not_found",
                "runtime": selectedRuntime.rawValue
            ], level: .error)
            run.status = .failed
            run.completedAt = Date()
            run.typedStopReason = .workspaceNotFound
            TaskStateMachine.failFromRuntime(task, modelContext: modelContext, at: run.completedAt ?? Date())
            let event = TaskEvent(task: task, eventType: TaskEventTypes.System.error,
                payload: "Workspace directory not found: \(codeDir)", run: run)
            modelContext.insert(event)
            return
        }

        let dockerPreflight = await AgentRuntimeLaunchPreflight.preflightDockerImageBeforeLaunchResult(
            task: task,
            run: run,
            modelContext: modelContext,
            phase: auditPhase, imageReadinessChecker: imageReadinessChecker, launchTask: launchTask, isCancelled: { [stopRequested] in stopRequested.withLock { $0 } }
        )
        guard !cancellationRequested, !Task.isCancelled, task.status != .cancelled else {
            return AgentRuntimeLaunchPreflight.settleStop(task: task, run: run, modelContext: modelContext)
        }
        guard dockerPreflight.didPass else { return }
        executionPolicy.localDockerEndpoint = dockerPreflight.localDockerEndpoint

        let approvedSandboxPaths = TaskLaunchResourceResolver.approvedSandboxReadablePaths(
            from: executionPolicy.permissionGrantsOverride ?? [], homeDirectoryPath: FileManager.default.homeDirectoryForCurrentUser.path)
        guard AgentRuntimeLaunchPreflight.preflightCredentialProjectionBeforeLaunch(
            task: task, run: run,
            modelContext: modelContext,
            phase: auditPhase,
            codeDirectory: codeDir, lease: executionPolicy.admittedResourceClaims, workspaceAccess: executionWorkspaceAccess, request: turnBegin.request, launchTask: launchTask,
            inputPaths: AgentRuntimeRunEnvironmentContext.readOnlyInputPaths(for: launchTask, contextText: providerLaunchContextText, approvedSandboxReadablePaths: approvedSandboxPaths)
        ) else {
            return
        }

        let executionPath: String
        let shouldCleanupIsolation: Bool
        if runtimeAdapter.shouldPrepareIsolation(phase: auditPhase) {
            do {
                executionPath = try await IsolationService.prepare(task: launchTask)
                shouldCleanupIsolation = true
                if executionPath != TaskWorkspaceAccess(task: launchTask).effectiveWorkspacePath {
                    let isoEvent = TaskEvent(task: task, eventType: TaskEventTypes.Tool.use,
                        payload: "Isolation: \(launchTask.isolationStrategy.rawValue) -> \(executionPath)", run: run)
                    modelContext.insert(isoEvent)
                }
            } catch {
                AppLogger.audit(.isolationFailed, category: "Isolation", taskID: task.id, fields: [
                    "error_type": String(describing: type(of: error)),
                    "runtime": selectedRuntime.rawValue
                ], level: .error)
                run.status = .failed
                run.completedAt = Date()
                run.typedStopReason = .isolationFailed
                TaskStateMachine.failFromRuntime(task, modelContext: modelContext, at: run.completedAt ?? Date())
                let event = TaskEvent(task: task, eventType: TaskEventTypes.System.error,
                    payload: "Workspace isolation failed: \(error.localizedDescription)", run: run)
                modelContext.insert(event)
                return
            }
        } else {
            executionPath = codeDir
            shouldCleanupIsolation = false
        }
        let executionContext = AgentRuntimeExecutionContext.make(
            launchTask: launchTask,
            executionPath: executionPath,
            shouldCleanupIsolation: shouldCleanupIsolation
        )
        let executionTask = executionContext.task
        onExecutionContext?(executionContext)
        defer {
            if !retainIsolationAfterExecution {
                executionContext.cleanup()
            }
        }

        let runEnvironment = AgentRuntimeRunEnvironmentContext.prepare(
            task: executionTask, currentDirectory: executionPath, providerLaunchContextText: providerLaunchContextText,
            workspaceAccess: executionWorkspaceAccess,
            approvedSandboxReadablePaths: approvedSandboxPaths, runsProjectCommands: executionOwner.decideContainerProjectCommands)
        run.executionEnvironmentSnapshotJSON = ExecutionEnvironmentStore.encodeSnapshot(runEnvironment.runSnapshot)
        let workspaceOrientation = await WorkspaceOrientationPromptGuidance.load(directory: executionPath)
        let projectInstructions = await ContainerTaskProjectSettings.missingInstructions(runtime: selectedRuntime, environment: runEnvironment.runSnapshot, workspacePath: executionPath)
        let inputFolder = TaskWorkspaceAccess(task: executionTask).taskFolder
        var folderWalk: TaskFolderInventory.FreshWalk // the prompt below reads this real walk, never the kept list
        do {
            folderWalk = try await TaskInputManifest(inputs: executionTask.inputs).persistOffMainActor(taskFolder: inputFolder) { [stopRequested] in stopRequested.withLock { $0 } }
        } catch {
            run.status = .failed
            run.completedAt = Date()
            run.stopReason = "input_manifest_failed"
            TaskStateMachine.failFromRuntime(task, modelContext: modelContext, at: run.completedAt ?? Date())
            modelContext.insert(TaskEvent(task: task, eventType: TaskEventTypes.System.error,
                payload: "Could not prepare the selected input index: \(error.localizedDescription)", run: run))
            WorkspacePersistenceCoordinator.saveAndAutoExport(workspace: task.workspace, modelContext: modelContext,
                taskID: task.id, auditFields: ["operation": "input_manifest_failed"])
            return
        }
        guard !cancellationRequested, task.status != .cancelled else {
            return AgentRuntimeLaunchPreflight.settleStop(task: task, run: run, modelContext: modelContext)
        }
        let basePrompt = TaskFolderInventory.whileReading(folderWalk) { (auditPhase == .resume && approvedPlan == nil
            ? AgentPromptBuilder.buildFreshFollowUpPrompt(message: sessionMessage ?? startPayload,
                task: executionTask, executionPolicy: executionPolicy)
            : promptOverride) ?? buildPrompt(
            for: executionTask,
            executionPolicy: executionPolicy,
            capabilityResolutionSnapshot: capabilityResolutionSnapshot
        ) }
        let policyPrompt = AskGitPullRequestWorkflowPolicy.appendingProviderGuidance(
            to: basePrompt,
            task: executionTask,
            permissionPolicy: launchPermissionPolicy,
            contextText: providerLaunchContextText
        )
        let readinessPrompt = GitHubCapabilityLaunchContext.appendingProviderGuidance(
            to: policyPrompt,
            repositoryStatus: githubRepositoryStatus
        )
        var prompt = runEnvironment.appendingContainerGuidance(to: readinessPrompt)
        if requiresWorkspaceConsultation {
            prompt += "\n\n" + TaskWorkspaceConsultationPolicy.providerGuidance
        }
        var launchResourcePlan = TaskLaunchResourceResolver.resolve(
            task: executionTask,
            runID: run.id,
            runtime: selectedRuntime,
            phase: auditPhase,
            prompt: prompt,
            contextText: providerLaunchContextText,
            workspacePath: executionPath,
            executionEnvironment: runEnvironment.runSnapshot,
            capabilityResolutionSnapshot: capabilityResolutionSnapshot,
            runtimePermissionGrants: executionPolicy.permissionGrantsOverride ?? [],
            permissionPolicy: launchPermissionPolicy,
            workspaceAccess: executionWorkspaceAccess,
            requiresWorkspaceConsultation: requiresWorkspaceConsultation,
            admittedWritableGitMetadataRoots: TaskExecutionResourceClaimResolver
                .admittedWritableGitMetadataRoots(for: turnBegin.request, task: launchTask),
            // appliedRuntime.requirements is already resolved above (~line 528),
            // so no reordering was needed here — closes the last spot that
            // independently re-derived GitHub host-control routing instead of
            // reusing the resolver's single precomputed answer.
            precomputedRuntimeRequirements: appliedRuntime.requirements,
            runtimeCapabilityProfile: executionPolicy.runtimeCapabilityProfile
        )
        TaskLaunchResourceManifestStore.persist(launchResourcePlan, task: task)
        let budgetEnforcementMode = currentBudgetEnforcementMode
        AgentRuntimeCapabilityLaunchAudit.logResolution(
            for: task,
            runtime: selectedRuntime,
            phase: auditPhase,
            contextText: providerLaunchContextText,
            capabilityResolutionSnapshot: capabilityResolutionSnapshot
        )
        await AgentRuntimeCapabilityLaunchAudit.logGitHubCLIPreflightIfNeeded(
            for: task,
            runtime: selectedRuntime,
            phase: auditPhase,
            contextText: providerLaunchContextText,
            capabilityResolutionSnapshot: capabilityResolutionSnapshot,
            repositoryStatus: githubRepositoryStatus
        )
        let policyRenderer = AgentRuntimeAdapterRegistry.policyRenderer(for: selectedRuntime)
        let providerCapabilities = selectedRuntime == .copilotCLI
            ? executionPolicy.copilotCapabilities.map { AgentRuntimePolicyCapabilities(copilotCLI: $0) }
                ?? policyRenderer.policyCapabilities(executablePath: launchSettings.executablePath)
            : policyRenderer.policyCapabilities(executablePath: launchSettings.executablePath)
        let runPermissionPolicy = launchPermissionPolicy
        let manifest = AgentPolicyManifestService.recordPreflightManifest(
            task: task,
            run: run,
            runtime: selectedRuntime,
            model: executionTask.model,
            workspacePath: executionPath,
            phase: auditPhase,
            permissionPolicy: runPermissionPolicy,
            executionPolicy: executionPolicy,
            defaultPolicyLevelRaw: defaultAgentPolicyLevelRaw,
            providerCapabilities: providerCapabilities,
            runtimeCapabilityProfile: runtimeCapabilityProfile,
            contextText: providerLaunchContextText,
            capabilityResolutionSnapshot: capabilityResolutionSnapshot,
            launchResourcePlan: launchResourcePlan,
            precomputedRuntimeRequirements: appliedRuntime.requirements,
            modelContext: modelContext
        )
        guard shouldStartProvider(with: manifest, task: task, run: run, modelContext: modelContext, phase: auditPhase) else {
            return
        }
        executionPolicy = executionPolicy.withRemoteSSHRoute(RemoteWorkspaceJobLaunchPolicy.prepare(
            task: executionTask, runID: run.id, owner: executionOwner, context: modelContext, route: RemoteWorkspaceSSHRoute.resolve(
            task: executionTask, manifest: manifest, requirements: appliedRuntime.requirements,
            environment: runEnvironment.runSnapshot, runtimeCapabilityProfile: runtimeCapabilityProfile,
            hostControlHelperAvailable: processRunner.isHostControlBrokerAvailable()), resourcePlan: &launchResourcePlan))
        let instructionMode = runtimeConfiguration.copilotRepositoryInstructionMode
        let repositoryInstructions = selectedRuntime == .copilotCLI
            ? await Task.detached(priority: .utility) {
                CopilotRepositoryInstructions.load(workspacePath: executionPath, mode: instructionMode)
            }.value : nil
        let launchSignature = ProviderLaunchSignatureService.make(
            for: task,
            manifest: manifest,
            contextText: providerLaunchContextText,
            capabilityResolutionSnapshot: capabilityResolutionSnapshot, launchResourcePlan: launchResourcePlan,
            repositoryInstructionContract: repositoryInstructions?.signatureComponent
        )
        if let repositoryInstructions {
            do {
                try CopilotInstructionSessionService.resetIfNeeded(task: task, instructions: repositoryInstructions,
                    context: modelContext, admittedRunID: run.id)
            } catch {
                run.status = .failed
                run.completedAt = Date()
                run.stopReason = "instruction_policy_active_execution"
                TaskStateMachine.failFromRuntime(task, modelContext: modelContext, at: run.completedAt ?? Date())
                modelContext.insert(TaskEvent(task: task, eventType: TaskEventTypes.System.error,
                    payload: "Copilot still has an active execution; its session policy was not changed.", run: run))
                WorkspacePersistenceCoordinator.saveAndAutoExport(workspace: task.workspace, modelContext: modelContext,
                    taskID: task.id, auditFields: ["operation": "instruction_policy_active_execution"])
                return
            }
        }
        // OpenCode, Antigravity and Cursor keep their stores under HOME (OpenCode also XDG_DATA_HOME / OPENCODE_DB), which an attached skill may redirect for the launch.
        let baseLaunchEnvironment = ProcessInfo.processInfo.environment.merging(["HOME": providerSessionStoreHome]) { _, home in home }
        let providerLaunchEnvironment = [.openCodeCLI, .antigravityCLI, .cursorCLI].contains(selectedRuntime)
            ? baseLaunchEnvironment.merging(AgentRuntimeProcessRunner.scopedEnvironmentVariables(
                for: executionTask,
                capabilityScope: capabilityResolutionSnapshot.providerLaunch,
                contextText: providerLaunchContextText,
                executionPolicy: executionPolicy,
                runtimeRequirements: appliedRuntime.requirements
            )) { _, scoped in scoped }
            : baseLaunchEnvironment
        let nativeContinuationDecision = ProviderNativeContinuationPolicy.resolve(
            for: task,
            currentRun: run,
            runtimeAdapter: runtimeAdapter,
            phase: auditPhase,
            currentLaunchSignature: launchSignature,
            grantNeutralizingStrings: ProviderLaunchSignatureService.grantStrings(for: manifest),
            providerHomeDirectory: launchSettings.homeDirectory,
            userHome: providerSessionStoreHome,
            environment: providerLaunchEnvironment
        )
        let nativeContinuationSessionID = nativeContinuationDecision.sessionID
        // What a launch without the resume sends, kept in case a resumed turn comes back empty.
        let historyGuidance = runtimeCapabilityProfile.canDeliverHostControlPlane
            && appliedRuntime.requirements.offeredHostControlTools.contains("history")
            ? TaskHistoryRetrievalGuidance.prompt : ""
        let offersGitHub = runtimeCapabilityProfile.canDeliverHostControlPlane
            && appliedRuntime.requirements.offeredHostControlTools.contains("github")
        let reviewThreadGuidance = offersGitHub ? GitHubCapabilityLaunchContext.reviewThreadGuidance(
            usesCLIRelay: runtimeCapabilityProfile.usesHostControlCLIRelay
        ) : ""
        // Said with the level the broker binding uses, so what the agent is
        // told a proposal does and what the broker does with it agree.
        let sshRoute = executionPolicy.remoteSSHRoute
        let autoSendGuidance = { (text: String) in
            RemoteWorkspaceSSHRoute.appendingRunGuidance(to: HostControlPlanePromptGuidance.appendingAutoSendGuidance(
                to: text,
                policyLevel: manifest.policyLevel,
                usesHostControlCLIRelay: runtimeCapabilityProfile.usesHostControlCLIRelay,
                offersGitHubHostTool: offersGitHub
            ), route: sshRoute)
        }
        prompt = autoSendGuidance(prompt)
        // Appended after the resource resolver read the prompt, so README text
        // never steers capability scoping; and to a native resume as well, whose
        // session may predate the orientation and whose folder may have changed.
        let orientedPrompt = workspaceOrientation.appending(to: prompt) + historyGuidance + reviewThreadGuidance + projectInstructions
        let promptWithoutResume = repositoryInstructions?.appending(to: orientedPrompt) ?? orientedPrompt
        // Compact only after this launch has proved native continuation safe; fresh handoffs (including changed signatures) keep the wider context.
        if auditPhase == .resume, approvedPlan == nil, nativeContinuationSessionID != nil {
            folderWalk = await TaskOutputDiscovery.current(folderWalk, of: inputFolder) { [stopRequested] in stopRequested.withLock { $0 } } // walked again if a save overtook it
            if !cancellationRequested { TaskFolderInventory.whileReading(folderWalk) { prompt = autoSendGuidance(AgentContinuationPrompt.build(message: sessionMessage ?? startPayload,
                task: executionTask, executionPolicy: executionPolicy,
                permissionPolicy: launchPermissionPolicy, contextText: providerLaunchContextText,
                repositoryStatus: githubRepositoryStatus, runEnvironment: runEnvironment)) } } // stopped meanwhile: the guard below settles it
            if requiresWorkspaceConsultation {
                prompt += "\n\n" + TaskWorkspaceConsultationPolicy.providerGuidance
            }
        }
        prompt = workspaceOrientation.appending(to: prompt) + historyGuidance + reviewThreadGuidance + projectInstructions
        prompt = repositoryInstructions?.appending(to: prompt) ?? prompt
        logContextPromptDiagnostics(for: task, prompt: prompt, phase: auditPhase)
        guard AgentRuntimeBudgetPolicy.enforcePromptBudgetIfNeeded(
            prompt: prompt,
            task: task,
            run: run,
            modelContext: modelContext,
            phase: auditPhase,
            runtime: selectedRuntime,
            budgetEnforcementMode: budgetEnforcementMode,
            alreadyUsedTokens: executionOwner.isRecovery ? executionOwner.record.limits.tokensSpent : 0,
            tokenCeiling: executionOwner.record.limits.tokenCeiling
        ) else {
            return
        }
        if auditPhase == .resume {
            AppLogger.audit(.taskResumed, category: "Worker", taskID: task.id, fields: [
                "mode": task.sessionId == nil ? "fresh_follow_up" : "session_follow_up",
                "runtime": selectedRuntime.rawValue,
                "supports_native_continuation": String(runtimeAdapter.descriptor.supportsNativeContinuation),
                "uses_native_continuation": String(nativeContinuationSessionID != nil),
                "continuation_mode": nativeContinuationSessionID == nil ? "rebuilt_prompt" : "native_plus_rebuilt_prompt",
                "native_continuation_skip_reason": nativeContinuationDecision.skipReason,
                "launch_signature_matched": String(nativeContinuationDecision.signatureMatched),
                "native_session_prefix": nativeContinuationSessionID.map { String($0.prefix(8)) } ?? "none",
                "workspace_id": task.workspace?.id.uuidString ?? "none"
            ], level: nativeContinuationSessionID == nil ? .debug : .info)
        }
        let launchExecutionPolicy = executionPolicy.applyingProviderRender(manifest.providerRender)
        let startTime = Date()
        guard let publicationBeforeGitStatus = await TaskGitPublicationWorkspaceBaselineService.capture(
            task: task,
            run: run,
            workspacePath: executionPath,
            modelContext: modelContext
        ) else {
            return
        }
        let beforeGitStatus = runtimeAdapter.recordsInferredFileChanges && !requiresWorkspaceConsultation
            ? publicationBeforeGitStatus
            : nil
        var beforeDirtyFingerprints: [String: AgentFileChangeDetector.FileFingerprint]?
        if let beforeGitStatus {
            beforeDirtyFingerprints = await BlockingWork.run {
                AgentFileChangeDetector.fileFingerprints(
                    for: AgentFileChangeDetector.absolutePaths(fromGitStatus: beforeGitStatus, workspacePath: executionPath),
                    workspacePath: executionPath
                )
            }
        }
        let taskFolderBeforeRun = await TaskFolderRunSnapshot.capture(for: task)
        await TaskFolderRunSnapshot.persistBaseline(taskFolderBeforeRun, task: task, run: run)
        let sourceCheckoutsBeforeRun = await TaskWorktreeSourceCheckoutWatch.capture(for: launchTask, sandboxEnforcement: executionPolicy.sandboxEnforcementSnapshot)
        // Preparation now suspends for Git and filesystem work. Cancellation
        // during that work must win before any provider process is launched.
        guard !cancellationRequested, !Task.isCancelled, task.status != .cancelled else {
            if run.status == .running {
                TaskRunLifecycleService.cancelTask(task, modelContext: modelContext, source: .userAction)
                WorkspacePersistenceCoordinator.saveAndAutoExport(workspace: task.workspace, modelContext: modelContext)
            }
            return
        }
        let capabilityScope = capabilityResolutionSnapshot.providerLaunch
        if !capabilityScope.behaviorSkills.isEmpty {
            let skillNames = capabilityScope.behaviorSkills.map(\.name).joined(separator: ", ")
            let skillEvent = TaskEvent(task: task, eventType: TaskEventTypes.System.skillActive,
                payload: "Active skills: \(skillNames)", run: run)
            modelContext.insert(skillEvent)
        }

        let mailAccess = StanfordOutlookMailRuntimeAccess.capture(for: task, in: capabilityScope,
            runtime: selectedRuntime, additionalGrants: executionPolicy.permissionGrantsOverride ?? [])
        HostControlBrokerSessionRegistry.shared.bindMailReader(mailAccess.makeReader(), taskID: task.id, runID: run.id)
        defer { HostControlBrokerSessionRegistry.shared.unbindMailReader(taskID: task.id, runID: run.id) }
        HostControlBrokerSessionRegistry.shared.bindHistory(container: modelContext.container, taskID: task.id, runID: run.id, ownerID: task.persistentModelID)
        defer { HostControlBrokerSessionRegistry.shared.unbindHistory(taskID: task.id, runID: run.id, ownerID: task.persistentModelID) }
        // The run's own level, fixed here: a write the agent asks for is sent
        // or left for review by the level the run launched with.
        let coordinatorFactory = connectorMutationCoordinatorFactory
        let reviewServiceFactory = gitHubReviewPublicationServiceFactory
        HostControlBrokerSessionRegistry.shared.bindExternalActions(
            BrokeredExternalActionBridge(handler: BrokeredExternalActionHandler(
                modelContext: modelContext,
                taskID: task.id,
                runID: run.id,
                policyLevel: manifest.policyLevel, approvalGrants: manifest.approvalGrants,
                makeCoordinator: { coordinatorFactory?($0) ?? ConnectorMutationCoordinator(modelContext: $0) },
                makeReviewService: { reviewServiceFactory?($0) ?? GitHubReviewPublicationService(modelContext: $0) }
            )),
            taskID: task.id,
            runID: run.id
        )
        defer { HostControlBrokerSessionRegistry.shared.unbindExternalActions(taskID: task.id, runID: run.id) }
        let pendingEvents = OrderedMainActorTaskQueue { executionOwner.isActive && !wait.retired }
        executionOwner.remoteWorkExcluded = launchExecutionPolicy.remoteSSHRoute == nil
            && !runEnvironment.runSnapshot.providerRunsInsideContainer
        if supervisionEnabled {
            let investigator = utilityRuntimeConfiguration(for: .verifier, task: task,
                fallbackRuntime: selectedRuntime, preferredModel: validationModel, modelContext: modelContext)
            processRunner.configureSupervision(.make(task: task, run: run, modelContext: modelContext,
                runtime: selectedRuntime, configuration: investigator, pendingEvents: pendingEvents,
                remoteRoute: launchExecutionPolicy.remoteSSHRoute, turnIntent: launchExecutionPolicy.turnIntentSnapshot,
                workspacePath: executionPath,
                investigatorOverride: supervisionInvestigatorOverride, executionOwner: executionOwner))
        }
        defer { processRunner.configureSupervision(nil) }
        let eventPipeline = AgentRuntimeEventPipelineBox(
            supportsAstraRunProtocol: runtimeAdapter.descriptor.supportsAstraRunProtocol
        )
        let recordingState = AgentEventRecordingState()
        recordingState.recordsExternalActions = !ExternalActionPolicy.asksUser(for: .agentCommand, level: manifest.policyLevel)
        let streamTelemetry = runtimeAdapter.recordsStreamTelemetry ? AgentRuntimeStreamTelemetry() : nil
        let streamDebugCapture = AgentRuntimeStreamDebugCapture.makeIfEnabled()
        let semanticProgressTimeout = AgentRuntimeProgressTimeoutPolicy.semanticProgressTimeout(
            task: executionTask,
            phase: auditPhase,
            idleTimeoutSeconds: timeoutSeconds,
            followsUpDeliveredRequest: executionPolicy.followsUpDeliveredRequest
        )
        // Record only admitted attempts, paired with the session this launch uses.
        // Fresh launches acquire their session ID from the provider's start event.
        run.providerSessionId = nativeContinuationSessionID
        ProviderLaunchSignatureService.record(launchSignature, task: task, run: run, modelContext: modelContext)
        let discardedUsage = DiscardedAttemptUsage()
        let sessionUsageBaseline = nativeContinuationSessionID == nil ? .zero
            : ProviderSessionUsageEpoch.baseline(for: run, in: task)
        if sessionUsageBaseline.reconciliationPending {
            ClaudeSessionUsageEvidence.markUnconfirmed(task: task, run: run, context: modelContext)
        }
        let persistRecordedEvent: (AgentRuntimeRecordedEvent) -> Void = { event in
            pendingEvents.add { [weak self] in
                guard self != nil, !wait.retired else { return }
                PerformanceSignposts.persistProviderEvent {
                    runtimeAdapter.recordWorkerStreamEvent(
                        event,
                        mode: recordingMode,
                        task: task,
                        run: run,
                        modelContext: modelContext,
                        recordingState: recordingState
                    )
                }
                if let parsed = runtimeAdapter.callbackEvent(from: event) {
                    onEvent(parsed)
                }
            }
        }
        let handleLine: (String, Bool) -> Void = { line, parsesJSONLines in
            PerformanceSignposts.processStreamLine {
                streamTelemetry?.recordRawLine(parsesJSONLines: parsesJSONLines)
                streamDebugCapture?.recordLine(line, parsesJSONLines: parsesJSONLines)
                if selectedRuntime == .claudeCode, let snapshot = ClaudeSessionUsageSnapshot(line: line) {
                    pendingEvents.add { [weak self] in
                        guard self != nil, !wait.retired else { return }
                        ClaudeSessionUsageEvidence.record(snapshot, task: task, run: run, context: modelContext)
                    }
                }
                let parsedBatch = PerformanceSignposts.parseProviderStream {
                    runtimeAdapter.parseWorkerStreamEvents(line: line, parsesJSONLines: parsesJSONLines)
                }
                parsedBatch.recordParsed(to: streamTelemetry)
                parsedBatch.recordParsed(to: streamDebugCapture, rawLine: line)
                let emittedEvents = discardedUsage.apply(to: parsedBatch.events.flatMap {
                    runtimeAdapter.processWorkerStreamEvent($0, pipeline: eventPipeline)
                })
                let emittedBatch = AgentRuntimeStreamEventBatch(events: emittedEvents)
                emittedBatch.recordEmitted(to: streamTelemetry)
                emittedBatch.recordEmitted(to: streamDebugCapture)
                for filtered in emittedEvents { persistRecordedEvent(filtered) }
            }
        }
        // A resumed turn on a runtime that sometimes answers with reasoning only is held
        // until it shows real output, so an empty one can be re-run without the resume.
        let emptyTurnGate = nativeContinuationSessionID != nil && runtimeAdapter.descriptor.retriesEmptyResumedTurnWithoutResume
            ? NativeResumeEmptyTurnGate(isSubstantiveLine: { line, parsesJSONLines in
                runtimeAdapter.parseWorkerStreamEvents(line: line, parsesJSONLines: parsesJSONLines)
                    .agentEvents.contains(where: NativeResumeEmptyTurnGate.isSubstantive)
            })
            : nil
        let launchTimeoutSeconds = timeoutSeconds
        let launchLiveApprovalsEnabled = liveApprovalsEnabled
        let launchMaxRunSeconds = min(maxRunSeconds > 0 ? maxRunSeconds : .greatestFiniteMagnitude, executionOwner.record.limits.secondsRemaining)
        let recoveryTokensSpent = executionOwner.isRecovery ? executionOwner.record.limits.tokensSpent : 0
        let recoveryTurnsSpent = executionOwner.isRecovery ? max(0, executionTask.maxTurns - executionOwner.record.limits.turnsRemaining) : 0
        var supervisionReservations = 0
        let launchProcess: (String, String?, NativeResumeEmptyTurnGate?, TimeInterval, Int, Int) async -> AgentProcessResult = { launchPrompt, nativeSessionID, gate, launchMaxRun, priorTurns, priorTokens in
            // A retired wait may return before its producer; retain both
            // launch graphs until the producer really finishes.
            defer { withExtendedLifetime((executionContext, launchProjection)) {} }
            var attemptPolicy = launchExecutionPolicy
            attemptPolicy.recoveryAllowance = executionOwner.record.limits
            attemptPolicy.providerTurnsAlreadyUsed = priorTurns + recoveryTurnsSpent
            attemptPolicy.providerTokensAlreadyUsed = RuntimeUsageArithmetic.adding(RuntimeUsageArithmetic.adding(priorTokens, supervisionReservations), recoveryTokensSpent)
            attemptPolicy.providerSessionUsageBaseline = sessionUsageBaseline.budgetBaseline
            return await self.processRunner.runRuntimeProcess(
            adapter: runtimeAdapter,
            prompt: launchPrompt,
            task: executionTask,
            workspacePath: executionPath,
            executablePath: launchSettings.executablePath,
            homeDirectory: launchSettings.homeDirectory,
            permissionPolicy: runPermissionPolicy,
            executionPolicy: attemptPolicy,
            permissionManifest: manifest,
            budgetEnforcementMode: budgetEnforcementMode,
            timeoutSeconds: launchTimeoutSeconds,
            phase: auditPhase,
            contextText: providerLaunchContextText,
            nativeContinuationSessionID: nativeSessionID,
            copilotRepositoryInstructionMode: instructionMode,
            runID: run.id,
            launchResourcePlan: launchResourcePlan,
            capabilityResolutionSnapshot: capabilityResolutionSnapshot,
            runtimeRequirements: appliedRuntime.requirements,
            liveApprovalsEnabled: launchLiveApprovalsEnabled,
            noSemanticProgressTimeoutSeconds: semanticProgressTimeout,
            maxRunSeconds: launchMaxRun,
            onInteractiveAsk: { ask in
                guard await MainActor.run(body: { !wait.retired && executionOwner.isActive && !self.cancellationRequested }) else {
                    return .deny(message: "This execution was cancelled; late permission requests are refused.")
                }
                let outcome = await Self.interactiveAskHandler(
                    runtime: selectedRuntime, task: task, run: run,
                    permissionPolicy: runPermissionPolicy, manifest: manifest,
                    modelContext: modelContext, pendingEvents: pendingEvents,
                    isCurrent: { !wait.retired && executionOwner.isActive && executionOwner.record.cancellationRequested != true })(ask)
                guard await MainActor.run(body: { !wait.retired && executionOwner.isActive && !self.cancellationRequested }) else {
                    return .deny(message: "This execution was cancelled while waiting for approval.")
                }
                return outcome
            },
            onLine: { line, parsesJSONLines in
                guard let gate else { return handleLine(line, parsesJSONLines) }
                gate.accept(line, parsesJSONLines, forward: handleLine)
            }
            )
        }
        guard launchMaxRunSeconds > 0, executionOwner.record.limits.turnsRemaining > 0,
              recoveryTokensSpent < executionOwner.record.limits.tokenCeiling else {
            run.status = .budgetExceeded; run.completedAt = Date(); run.stopReason = "recovery_limits_exhausted"
            RuntimeExecutionOwner.report("The interrupted task has no remaining execution allowance. Recovery did not reset its limits.", task: task, context: modelContext, pause: true)
            return
        }
        let firstAttemptStartedAt = Date()
        var result = await wait.run {
            await launchProcess(prompt, nativeContinuationSessionID, emptyTurnGate, launchMaxRunSeconds, 0, 0)
        }
        if wait.retired {
            await TaskWorktreeSourceCheckoutWatch.record(since: sourceCheckoutsBeforeRun, task: task, run: run, modelContext: modelContext)
            let cancellation = TaskRunLifecycleService.cancelTask(task, modelContext: modelContext, source: .userAction)
            TaskRunLifecycleService.persist(summary: cancellation, modelContext: modelContext)
            return
        }
        supervisionReservations = RuntimeUsageArithmetic.adding(supervisionReservations, result.supervisionReservedTokens ?? 0)
        if let emptyTurnGate {
            if emptyTurnGate.producedNothing, result.exitCode == 0, !result.stoppedByASTRA, !cancellationRequested,
               executionOwner.authorizeAutomaticRestart() {
                // The resumed turn ended cleanly with reasoning only. Re-run it once without the resume.
                AppLogger.audit(.taskResumed, category: "Worker", taskID: task.id, fields: [
                    "continuation_retry": "empty_resumed_turn",
                    "runtime": selectedRuntime.rawValue,
                    "native_session_prefix": nativeContinuationSessionID.map { String($0.prefix(8)) } ?? "none",
                    "prompt_chars": String(promptWithoutResume.count)
                ], level: .warning)
                // The attempt's output is not shown, but what it cost still counts against the run.
                discardedUsage.record(from: emptyTurnGate.discard().flatMap {
                    runtimeAdapter.parseWorkerStreamEvents(line: $0.text, parsesJSONLines: $0.parsesJSONLines).agentEvents
                })
                // The abandoned session must not stay the task's resumable one, however this re-run ends
                // (a hard budget stop below, a failure before its init frame); a successful init replaces it.
                run.providerSessionId = nil
                task.sessionId = nil
                // The full-history prompt is larger than the compact one that was budget-checked.
                guard AgentRuntimeBudgetPolicy.enforcePromptBudgetIfNeeded(
                    prompt: promptWithoutResume,
                    task: task,
                    run: run,
                    modelContext: modelContext,
                    phase: auditPhase,
                    runtime: selectedRuntime,
                    budgetEnforcementMode: budgetEnforcementMode,
                    alreadyUsedTokens: max(executionOwner.record.limits.tokensSpent,
                        RuntimeUsageArithmetic.adding(RuntimeUsageArithmetic.adding(recoveryTokensSpent, discardedUsage.totalTokens), supervisionReservations)),
                    tokenCeiling: executionOwner.record.limits.tokenCeiling
                ) else {
                    // The run ends here, but the discarded attempt still spent what it spent.
                    for event in discardedUsage.unappliedEvents() { persistRecordedEvent(event) }
                    await pendingEvents.drainAll()
                    await TaskWorktreeSourceCheckoutWatch.record(since: sourceCheckoutsBeforeRun, task: task, run: run, modelContext: modelContext)
                    RuntimeSupervisionUsageRecorder.record(supervisionReservations,
                        task: task, run: run, modelContext: modelContext)
                    WorkspacePersistenceCoordinator.saveAndAutoExport(workspace: task.workspace, modelContext: modelContext)
                    return
                }
                prompt = promptWithoutResume
                // maxRunSeconds bounds the whole run, so the re-run only gets what the first attempt left.
                let remainingRunSeconds = min(executionOwner.record.limits.secondsRemaining,
                    max(0, launchMaxRunSeconds - Date().timeIntervalSince(firstAttemptStartedAt)))
                // The empty attempt spent one provider turn of the run's maxTurns.
                if remainingRunSeconds <= 0 {
                    result = AgentProcessResult(exitCode: -1, runtimeStopReason: "recovery_limits_exhausted",
                        runtimeStopMessage: "The remaining execution time expired before recovery.", budgetExceeded: true)
                } else {
                    result = await wait.run { await launchProcess(prompt, nil, nil, remainingRunSeconds, 1, discardedUsage.totalTokens) }
                    if wait.retired {
                        await TaskWorktreeSourceCheckoutWatch.record(since: sourceCheckoutsBeforeRun, task: task, run: run, modelContext: modelContext)
                        let cancellation = TaskRunLifecycleService.cancelTask(task, modelContext: modelContext, source: .userAction)
                        TaskRunLifecycleService.persist(summary: cancellation, modelContext: modelContext)
                        return
                    }
                }
                supervisionReservations = RuntimeUsageArithmetic.adding(supervisionReservations, result.supervisionReservedTokens ?? 0)
            } else {
                emptyTurnGate.flush(forward: handleLine)
            }
        }
        let flushedBatch = runtimeAdapter.flushWorkerStreamEvents(pipeline: eventPipeline)
        flushedBatch.recordEmitted(to: streamTelemetry)
        flushedBatch.recordEmitted(to: streamDebugCapture)
        for event in flushedBatch.events + discardedUsage.unappliedEvents() {
            persistRecordedEvent(event)
        }
        await pendingEvents.drainAll()
        AgentEventRecorder.commitUnresolvedFileChanges(
            recordingState: recordingState,
            task: task,
            run: run,
            modelContext: modelContext,
            processExitedCleanly: result.exitCode == 0 && result.providerTurnEnded != false
                && !result.stoppedByASTRA && !cancellationRequested
        )
        AssistantMessageRecording.recordMessageIndex(for: run, task: task, modelContext: modelContext, recordingState: recordingState)
        runtimeAdapter.recordPostProcessEvents(context: AgentRuntimePostProcessContext(
            homeDirectory: launchSettings.homeDirectory,
            task: task,
            run: run,
            runStartedAt: startTime,
            modelContext: modelContext,
            recordingState: recordingState,
            recordingMode: recordingMode,
            onEvent: onEvent
        ))
        // Some providers discover their session from disk only after the
        // process returns. Publish and verify that identity before settlement,
        // through the same owner used for streamed session frames. A run
        // rejected before launch has only a requested ID, not a discovered one.
        if executionOwner.record.hasProviderLaunch {
            do { try await executionOwner.session(run.providerSessionId) }
            catch {
                result = result.applyingOwnershipObservations(nativeSessionFailure: error.localizedDescription,
                    supervisionTokens: result.supervisionReservedTokens,
                    acknowledgedPermissions: result.acknowledgedPermissionRequestIDs,
                    writtenPermissions: result.writtenPermissionRequestIDs)
            }
        }
        Self.recordEstimatedUsageIfProviderDidNotReport(
            runtimeAdapter: runtimeAdapter,
            selectedRuntime: selectedRuntime,
            prompt: prompt,
            task: task,
            run: run,
            modelContext: modelContext,
            providerStarted: executionOwner.record.hasProviderLaunch
        )
        RuntimeSupervisionUsageRecorder.record(supervisionReservations,
            task: task, run: run, modelContext: modelContext)
        executionOwner.reconcileUsage()
        let streamSnapshot = streamTelemetry?.snapshot()

        if let beforeGitStatus, let beforeDirtyFingerprints {
            await AgentFileChangeDetector.appendInferredFileChanges(
                to: run,
                task: task,
                modelContext: modelContext,
                workspacePath: executionPath,
                beforeGitStatus: beforeGitStatus,
                beforeDirtyFingerprints: beforeDirtyFingerprints,
                runStart: startTime
            )
        }
        let taskFolderRecord = await TaskFolderRunSnapshot.recordChanges(
            since: taskFolderBeforeRun,
            task: task,
            run: run,
            runStartedAt: startTime,
            executionPath: executionPath
        )
        await TaskWorktreeSourceCheckoutWatch.record(since: sourceCheckoutsBeforeRun, task: task, run: run, modelContext: modelContext)
        run.completedAt = Date()
        run.exitCode = result.exitCode
        run.providerVersion = result.providerVersion
        ReadOnlyBoundaryEvidenceRecorder.record(result.readOnlyBoundaryEvidence, task: task, run: run, in: modelContext)
        streamDebugCapture?.recordStderr(result.error)
        if let streamSnapshot {
            runtimeAdapter.logStreamTelemetry(
                snapshot: streamSnapshot,
                task: task,
                run: run,
                phase: auditPhase,
                exitCode: result.exitCode
            )
        }
        if let streamDebugCapture {
            AgentRuntimeStreamDiagnostics.logStreamDebug(
                snapshot: streamDebugCapture.snapshot(),
                runtime: selectedRuntime,
                task: task,
                run: run,
                phase: auditPhase.rawValue,
                exitCode: result.exitCode
            )
        }
        var startupEvidence: String?
        if selectedRuntime == .copilotCLI, result.exitCode != 0, !cancellationRequested,
           !result.timedOut, streamSnapshot?.rawLineCount == 0,
           (result.error ?? "").isEmpty, (result.providerFailureOutput ?? "").isEmpty {
            let directory = CopilotStartupEvidence.directory(
                taskFolder: TaskWorkspaceAccess(task: executionTask).taskFolder, runID: run.id)
            startupEvidence = await Task.detached(priority: .utility) {
                CopilotStartupEvidence.read(directory: directory, since: startTime)
            }.value
        }
        let processSucceeded = result.exitCode == 0 || result.terminatedAfterTerminalProgress
        // Only Copilot's silent exit 1 looks at its home, with the launch's own
        // environment (a skill can point COPILOT_PROVIDERS_CONFIG elsewhere),
        // resolved only once that failure has happened.
        // Inside a container Copilot used the container's home, not the host's.
        let copilotHomeReport = await CopilotPostFailureHomeInspection.inspect(
            runtime: selectedRuntime, result: result, runOutput: run.output,
            stream: streamSnapshot, startupEvidence: startupEvidence,
            cancelled: cancellationRequested || task.status == .cancelled,
            providerRunsInsideContainer: runEnvironment.runSnapshot.providerRunsInsideContainer
        ) {
            let environment = baseLaunchEnvironment.merging(AgentRuntimeProcessRunner.scopedEnvironmentVariables(
                for: executionTask,
                capabilityScope: capabilityResolutionSnapshot.providerLaunch,
                contextText: providerLaunchContextText,
                executionPolicy: executionPolicy,
                runtimeRequirements: appliedRuntime.requirements
            )) { _, scoped in scoped }
            let sessionID = nativeContinuationSessionID
            let directory = executionPath
            return await Task.detached(priority: .utility) {
                CopilotHomeAccessCheck.inspect(resumeSessionID: sessionID, environment: environment, workingDirectory: directory)
            }.value
        }
        let failureDiagnostic = (processSucceeded || result.runtimeStopped || result.repetitionKilled || cancellationRequested || task.status == .cancelled) ? nil : AgentRuntimeFailureDiagnostic.classify(
            runtime: selectedRuntime,
            model: task.model,
            exitCode: result.exitCode,
            rawError: result.error,
            runOutput: [run.output, result.providerFailureOutput]
                .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .joined(separator: "\n"),
            providerVersion: result.providerVersion,
            stream: streamSnapshot,
            timedOut: result.timedOut,
            budgetExceeded: result.budgetExceeded,
            maxTurnsExceeded: result.maxTurnsExceeded, startupEvidence: startupEvidence,
            copilotHomeAccess: copilotHomeReport.map { report in { report } }
        )
        if let failureDiagnostic {
            AppLogger.audit(
                .runtimeFailureDiagnostic,
                category: "Worker",
                taskID: task.id,
                fields: failureDiagnostic.auditFields(phase: auditPhase.rawValue, stream: streamSnapshot),
                level: .error
            )
        }
        AppLogger.audit(.workerExited, category: "Worker", taskID: task.id, fields: [
            "exit_code": String(result.exitCode),
            "runtime": selectedRuntime.rawValue,
            "phase": auditPhase.rawValue,
            "terminated_after_terminal_progress": String(result.terminatedAfterTerminalProgress)
        ], level: processSucceeded ? .info : .warning)

        let resultCheckpoint = RuntimeTurnSettlementService.Checkpoint(
            requestID: turnBegin.request?.id, result: result, runtime: selectedRuntime,
                phase: auditPhase, executionPath: executionPath, launchSnapshot: .init(task: executionTask),
                permissionPolicy: launchPermissionPolicy, sandboxEnforcement: executionPolicy.sandboxEnforcementSnapshot,
                verifierRuntime: utilityRuntimeConfiguration(for: .verifier, task: task,
                    fallbackRuntime: selectedRuntime, preferredModel: validationModel, modelContext: modelContext),
                timeoutSeconds: timeoutSeconds, budgetEnforcementMode: budgetEnforcementMode.rawValue,
                effectiveTokenBudget: min(executionOwner.record.limits.tokenCeiling, AgentRuntimeProcessRunner.effectiveTokenBudget(for: executionTask)),
                tokensUsed: task.tokensUsed, agentReportedError: recordingState.agentReportedError(for: run),
                cancelled: cancellationRequested, failureDiagnostic: failureDiagnostic,
                approvedPlan: approvedPlan, chainedGoal: task.chainedGoal, scheduleID: task.originScheduleID,
                sessionMessage: runtimeAdapter.sessionTurnMessage(task: task, promptOverride: promptOverride,
                    startPayload: startEventPayload, sessionMessage: sessionMessage, phase: auditPhase),
                requestTokensUsed: executionOwner.record.limits.tokensSpent)

        // Before the outcome branches, not inside one. What the run left behind
        // for the user is waiting whether the run succeeded, was cancelled, or
        // failed right after leaving it; only a clean finish lets Auto allow a
        // connector the run reached for.
        RunBoundaryDiscovery.recordWhatTheRunLeftForTheUser(
            task: task,
            run: run,
            modelContext: modelContext,
            policyLevel: manifest.policyLevel,
            runFinishedCleanly: RuntimeTurnSettlementService.finishedCleanly(
                checkpoint: resultCheckpoint, taskStatus: task.status)
        )

        do {
            try RuntimeTurnSettlementService.capture(resultCheckpoint, task: task, run: run, modelContext: modelContext)
        } catch {
            RuntimeTurnSettlementService.reportPersistenceFailure(task: task, run: run, modelContext: modelContext)
            settlementHandled = true
            return
        }
        settlementHandled = true
        guard let checkpoint = try? RuntimeTurnSettlementService.checkpoint(for: run, task: task) else {
            RuntimeTurnSettlementService.reportPersistenceFailure(task: task, run: run, modelContext: modelContext)
            return
        }
        guard await RuntimeTurnSettlementService.settle(checkpoint: checkpoint, task: task, run: run,
            modelContext: modelContext, executionOwner: executionOwner,
            permissionPromotionPersistence: permissionPromotionPersistence) else { return }

        RuntimeTurnSettlementService.dispatchChainedTask(task: task, run: run, modelContext: modelContext)
        if runtimeAdapter.performsPostRunFollowUps(phase: auditPhase) {
            scheduleGeneratedTitleIfNeeded(for: task, selectedRuntime: selectedRuntime, modelContext: modelContext)
        }
        await TaskFolderRunSnapshot.settleBaseline(taskFolderRecord, task: task, run: run)
    }
    nonisolated static func durableFailureStopReason(category: AgentRuntimeFailureCategory?) -> TaskRunStopReason {
        guard let category,
              category != .providerProcessFailed,
              let reason = TaskRunStopReason.custom(category.rawValue) else { return .failed }
        return reason
    }
    @MainActor
    func cancel() {
        currentExecutionOwner?.requestCancellation()
        providerWait?.cancelProducer()
        cancellationRequested = true
        capabilityPreparationTask?.cancel()
        antigravityLaunchPreparation.cancel()
        processRunner.cancel()
    }
    @MainActor
    private func settlePrelaunchCancellation(task: AgentTask, modelContext: ModelContext,
                                            request: TaskTurnRequest?, localWorkStopped: Bool = true) {
        guard let owner = currentExecutionOwner else { return }
        RuntimePrelaunchCancellation.settle(task: task, request: request, owner: owner,
            context: modelContext, localWorkStopped: localWorkStopped)
    }

    @MainActor
    private func prepareCopilotCapabilities(
        executablePath: String, task: AgentTask, modelContext: ModelContext, request: TaskTurnRequest?
    ) async -> CopilotCapabilityResolution? {
        guard FileManager.default.isExecutableFile(atPath: executablePath) else {
            return .unavailable("Copilot executable is missing or is not executable.")
        }
        let preparation = Task {
            try await CopilotCLIRuntime.requiredCapabilities(
                executablePath: executablePath, timeout: min(timeoutSeconds, 60))
        }
        capabilityPreparationTask = preparation
        defer { capabilityPreparationTask = nil }
        do {
            let capabilities = try await withTaskCancellationHandler {
                try await preparation.value
            } onCancel: { preparation.cancel() }
            guard !cancellationRequested, !Task.isCancelled, task.status != .cancelled else {
                settlePrelaunchCancellation(task: task, modelContext: modelContext, request: request)
                return nil
            }
            return .answered(capabilities)
        } catch {
            if cancellationRequested || Task.isCancelled || error is CancellationError || task.status == .cancelled {
                settlePrelaunchCancellation(task: task, modelContext: modelContext, request: request)
                return nil
            }
            // Admission owns durable launch blocks and their TaskRun history,
            // including a binary removed after a cached readiness verdict.
            return .unavailable(error.localizedDescription)
        }
    }

    // MARK: - Private

    private func runtimeReadinessConfiguration(for runtime: AgentRuntimeID) -> RuntimeReadinessConfiguration {
        let providerSnapshot = providerSettingsSnapshotProvider()
        return RuntimeReadinessConfiguration(
            runtime: runtime,
            providerSettings: runtimeConfiguration.configuredProviderSettings,
            claudeProvider: providerSnapshot.claudeProvider,
            vertexProjectID: providerSnapshot.vertexProjectID,
            vertexRegion: providerSnapshot.vertexRegion,
            vertexOpusModel: providerSnapshot.vertexOpusModel,
            vertexSonnetModel: providerSnapshot.vertexSonnetModel,
            vertexHaikuModel: providerSnapshot.vertexHaikuModel,
            antigravityAuthMode: providerSnapshot.antigravityAuthMode,
            antigravityADCProject: providerSnapshot.antigravityADCProject
        )
    }

    @MainActor
    static func recordEstimatedUsageIfProviderDidNotReport(
        runtimeAdapter: any AgentRuntimeWorkerEventRecording,
        selectedRuntime: AgentRuntimeID,
        prompt: String,
        task: AgentTask,
        run: TaskRun,
        modelContext: ModelContext,
        providerStarted: Bool
    ) {
        guard providerStarted,
              runtimeAdapter.recordsEstimatedUsageWhenProviderUsageMissing,
              run.tokensUsed == 0,
              !ProviderUsageEvidence.hasReport(run: run, task: task) else {
            return
        }

        let estimatedInput = AgentRuntimeProcessRunner.estimatedLaunchInputTokens(
            prompt: prompt,
            runtime: selectedRuntime
        )
        let estimatedOutput = AgentProcessMonitor.estimatedTokenCount(for: run.output)
        let estimatedTotal = RuntimeUsageArithmetic.adding(estimatedInput, estimatedOutput)
        guard estimatedTotal > 0 else { return }

        run.tokensUsed = estimatedTotal
        run.inputTokens = estimatedInput
        run.outputTokens = estimatedOutput
        task.tokensUsed = RuntimeUsageArithmetic.adding(task.tokensUsed, estimatedTotal)

        let detail = "estimated tokens: \(estimatedTotal) (in: \(estimatedInput), out: \(estimatedOutput)) | provider usage unavailable"
        modelContext.insert(TaskEvent(task: task, eventType: TaskEventTypes.Task.stats, payload: detail, run: run))
        AppLogger.audit(.taskStats, category: "Worker", taskID: task.id, fields: [
            "tokens_total": String(estimatedTotal),
            "tokens_input": String(estimatedInput),
            "tokens_output": String(estimatedOutput),
            "runtime": selectedRuntime.rawValue,
            "source": "estimated_provider_usage_missing"
        ])
    }

    @MainActor
    private func logContextPromptDiagnostics(for task: AgentTask, prompt: String, phase: RunPhase) {
        AppLogger.audit(
            .contextPromptDiagnostics,
            category: "Worker",
            taskID: task.id,
            fields: TaskContextStateManager.promptDiagnosticsFields(
                task: task,
                prompt: prompt,
                phase: phase.rawValue
            ),
            level: .debug
        )
    }

    @MainActor
    private func utilityRuntimeConfiguration(
        for role: TaskRoleID,
        task: AgentTask,
        fallbackRuntime: AgentRuntimeID,
        preferredModel: String,
        modelContext: ModelContext
    ) -> AgentUtilityRuntimeConfiguration {
        let roleRuntime = TaskRoleProfileStore.utilityRuntime(
            for: role,
            task: task,
            defaultRuntimeID: fallbackRuntime.rawValue,
            defaultModel: preferredModel,
            validationModel: preferredModel,
            defaultBudget: task.tokenBudget,
            defaultPolicyLevelRaw: defaultAgentPolicyLevelRaw,
            providerSettings: runtimeConfiguration.configuredProviderSettings
        )
        TaskRoleProfileStore.recordSelected(roleRuntime.selection, task: task, modelContext: modelContext)
        return roleRuntime.configuration
    }

    @MainActor
    private func scheduleGeneratedTitleIfNeeded(
        for task: AgentTask,
        selectedRuntime: AgentRuntimeID,
        modelContext: ModelContext
    ) {
        guard task.runs.count == 1,
              task.title == String(task.goal.prefix(60)),
              let ws = task.workspace else {
            return
        }

        let goalText = task.goal
        let wsPath = ws.primaryPath
        let titleRuntime = utilityRuntimeConfiguration(
            for: .summarizer,
            task: task,
            fallbackRuntime: selectedRuntime,
            preferredModel: validationModel,
            modelContext: modelContext
        )
        let taskRef = task
        Task.detached {
            if let generated = await SpecEngine.generateTitle(
                goal: goalText,
                workspacePath: wsPath,
                utilityRuntime: titleRuntime
            ) {
                await MainActor.run {
                    taskRef.title = generated
                    taskRef.updatedAt = Date()
                }
            }
        }
    }

    @MainActor
    private func shouldStartProvider(
        with manifest: RunPermissionManifest,
        task: AgentTask,
        run: TaskRun,
        modelContext: ModelContext,
        phase: RunPhase
    ) -> Bool {
        let blockedDiagnostics = manifest.providerRender.diagnostics.filter { $0.severity == .blocked }
        guard !blockedDiagnostics.isEmpty else { return true }

        run.status = .failed
        run.completedAt = Date()
        run.typedStopReason = .policyBlocked
        TaskStateMachine.pauseForRuntimeReview(task, modelContext: modelContext, at: run.completedAt ?? Date())

        let details = blockedDiagnostics
            .map { diagnostic in
                let remediation = diagnostic.remediation.map { " Remediation: \($0)" } ?? ""
                return "- \(diagnostic.title): \(diagnostic.message)\(remediation)"
            }
            .joined(separator: "\n")
        modelContext.insert(TaskEvent(
            task: task,
            type: "error",
            payload: "Provider policy blocked this run before launch.\n\(details)",
            run: run
        ))
        modelContext.insert(TaskEvent.structuredPayloadEvent(
            task: task,
            eventType: TaskEventTypes.System.runtimeLaunchBlocked,
            payload: TaskRunLaunchBlockPayload.forPolicyDiagnostics(blockedDiagnostics),
            run: run
        ))
        AgentPolicyManifestService.recordPostRunSummary(task: task, run: run, modelContext: modelContext)
        WorkspacePersistenceCoordinator.saveAndAutoExport(
            workspace: task.workspace,
            modelContext: modelContext,
            taskID: task.id,
            auditFields: AgentRuntimeRunPersistence.fields(task: task, run: run, phase: phase)
        )
        AppLogger.audit(.workerBlocked, category: "Worker", taskID: task.id, fields: [
            "reason": "policy_blocked",
            "phase": phase.rawValue,
            "blocked_diagnostics": String(blockedDiagnostics.count),
            "policy_level": manifest.policyLevel.rawValue,
            "runtime": manifest.providerID.rawValue
        ], level: .warning)
        isRunning = false
        return false
    }

    typealias ProcessResult = AgentProcessResult
    typealias ProcessMonitor = AgentProcessMonitor

    static let compactionThreshold = AgentEventCompactor.threshold
    static let compactionKeepCount = AgentEventCompactor.keepCount

    @MainActor
    private func alignTaskModelWithSelectedRuntime(
        _ task: AgentTask,
        selectedRuntime: AgentRuntimeID,
        phase: RunPhase
    ) {
        let resolution = RuntimeModelAvailability.resolveModel(task.model, for: selectedRuntime)
        var fields = resolution.diagnosticFields(phase: phase)
        fields["task_runtime_id"] = task.runtimeID ?? "none"
        fields["default_runtime"] = runtimeConfiguration.defaultRuntimeID.rawValue
        AppLogger.audit(
            .runtimeModelSelection,
            category: "Worker",
            taskID: task.id,
            fields: fields,
            level: resolution.changed ? .info : .debug,
            fieldMaxLength: 200
        )
        guard resolution.changed else { return }
        task.model = resolution.resolvedModel
    }

    @MainActor
    private func clearMismatchedProviderSessionIfNeeded(
        for task: AgentTask,
        selectedRuntime: AgentRuntimeID,
        phase: RunPhase
    ) {
        guard let sessionID = task.sessionId?.trimmingCharacters(in: .whitespacesAndNewlines),
              !sessionID.isEmpty else {
            return
        }

        let sessionRun = task.runs
            .filter { $0.providerSessionId == sessionID }
            .max { $0.startedAt < $1.startedAt }
        let latestRun = task.runs.max { $0.startedAt < $1.startedAt }
        let owningRuntime = Self.runtimeID(from: sessionRun?.runtimeID)
            ?? Self.runtimeID(from: latestRun?.runtimeID)

        guard let owningRuntime, owningRuntime != selectedRuntime else {
            return
        }

        task.sessionId = nil
        AppLogger.audit(.workerSessionCleared, category: "Worker", taskID: task.id, fields: [
            "reason": "runtime_changed",
            "from_runtime": owningRuntime.rawValue,
            "to_runtime": selectedRuntime.rawValue,
            "phase": phase.rawValue,
            "history_run_count": String(task.runs.count)
        ], level: .info)
    }

    private static func runtimeID(from rawValue: String?) -> AgentRuntimeID? {
        rawValue.flatMap(AgentRuntimeID.init(rawValue:))
    }

    private static func approvedPlanExecutionPolicy(
        runtime: AgentRuntimeID,
        currentPermissionPolicy: PermissionPolicy,
        task: AgentTask,
        plan: TaskPlanPayload,
        step approvedStep: TaskPlanPayloadStep? = nil
    ) -> AgentRuntimeExecutionPolicy {
        AgentRuntimeExecutionPolicy.approvedPlan(
            runtime: runtime,
            currentPermissionPolicy: currentPermissionPolicy,
            allowedTools: approvedPlanAllowedTools(for: task, plan: plan, step: approvedStep)
        )
    }

    private static func approvedPlanAllowedTools(
        for task: AgentTask,
        plan: TaskPlanPayload,
        step approvedStep: TaskPlanPayloadStep? = nil
    ) -> [String] {
        // This resolves capabilities independently of the shared
        // `TaskCapabilityResolutionSnapshot` captured later in
        // `executeRuntimeSession`, and that is intentional, not a redundant
        // fifth resolution to fold into the snapshot: the allowed-tools set here
        // feeds the approved-plan `AgentRuntimeExecutionPolicy`, which is an
        // INPUT to `execute()` — but `execute()` runs
        // `TaskCapabilitySnapshotter.refreshForFreshRun` and only then captures
        // the authoritative launch snapshot. Reusing a snapshot taken at this
        // point would predate that refresh (and it's plan-scoped, layering the
        // approved step's likely tools on top). The launch snapshot remains the
        // enforcement authority; this is the pre-refresh planning view.
        var tools = Set(TaskCapabilityResolver(task: task).promptScope().resolver.resolvedProviderAllowedTools)
        let scopedSteps = approvedStep.map { [$0] } ?? plan.steps
        for step in scopedSteps {
            for tool in step.likelyTools {
                tools.insert(tool)
            }
            if stepLooksWebBacked(step) {
                tools.insert("WebFetch")
            }
        }
        if planTextLooksWebBacked(plan.title) || planTextLooksWebBacked(plan.goal) {
            tools.insert("WebFetch")
        }
        return Array(tools).sorted()
    }

    private static func stepLooksWebBacked(_ step: TaskPlanPayloadStep) -> Bool {
        planTextLooksWebBacked(step.title) ||
            planTextLooksWebBacked(step.detail) ||
            step.likelyTools.contains { ["WebFetch", "WebSearch"].contains($0) }
    }

    private static func planTextLooksWebBacked(_ text: String) -> Bool {
        let lower = text.lowercased()
        return ["http://", "https://", "web", "fetch", "research", "curl", "api", "ncbi"]
            .contains { lower.contains($0) }
    }

    /// Whether a runtime stop is final or the run should wait for the user.
    ///
    /// Internal rather than private so a test can pin the membership directly:
    /// the failure mode this list guards against — a deterministic stop parked
    /// in `pendingUser`, waiting on an approval that changes nothing — is
    /// invisible from the outside until someone notices a run that never moves.
    static func isTerminalRuntimeStop(_ reason: String) -> Bool {
        guard let stopReason = TaskRunStopReason(rawValue: reason) else { return false }
        // A launch refused before Copilot started (its home is unusable)
        // fails the task, as the readiness preflight's own refusal does.
        if stopReason.isDockerRuntimeBlocked || reason == RuntimeHomeAccessService.launchStopReason {
            return true
        }
        return [
            .providerPermissionDeniedBroadPermissions,
            .providerPermissionUnresumable,
            .providerNoActionableProgress,
            .providerNoSemanticProgress,
            .providerSemanticProgressStalled,
            .providerActiveToolStalled,
            .providerWorkspaceJobStalled,
            .providerSupervisorStalled,
            .providerRecoveryFailed,
            .providerSupervisionInconclusive,
            .providerSupervisionBudgetUnavailable,
            .providerRunWallClockExceeded,
            .providerTurnTimeLimitReached,
            .capabilitySessionExpired
        ].contains(stopReason)
    }

    @MainActor
    static func compactEvents(for task: AgentTask, modelContext: ModelContext) {
        AgentEventCompactor.compactEvents(for: task, modelContext: modelContext)
    }

    static func ensureSubAgentPermissions(at workspacePath: String, policy: PermissionPolicy, allowedTools: [String]) {
        if ClaudeSettingsStore.ensureSubAgentPermissions(
            at: workspacePath,
            policy: policy,
            allowedTools: allowedTools
        ) {
            AppLogger.audit(.workerStarted, category: "Worker", fields: [
                "event": "subagent_permissions_ensured",
                "policy": policy.rawValue
            ])
        }
    }

    @MainActor
    func buildPrompt(
        for task: AgentTask,
        executionPolicy: AgentRuntimeExecutionPolicy = .default,
        capabilityResolutionSnapshot: TaskCapabilityResolutionSnapshot? = nil
    ) -> String {
        AgentPromptBuilder.buildPrompt(
            for: task,
            executionPolicy: executionPolicy,
            capabilityResolutionSnapshot: capabilityResolutionSnapshot
        )
    }

    @MainActor
    func effectivePermissionPolicy(
        for task: AgentTask,
        selectedRuntime: AgentRuntimeID,
        executionPolicy: AgentRuntimeExecutionPolicy
    ) -> PermissionPolicy {
        let resolution = TaskPolicyStore.resolve(
            for: task,
            globalDefaultLevel: AgentPolicyLevel.normalized(defaultAgentPolicyLevelRaw),
            fallbackPermissionPolicy: skipPermissions ? .autonomous : permissionPolicy,
            executionPolicy: executionPolicy
        )
        return ProviderPolicyModeResolver.permissionPolicy(
            for: resolution.policy,
            runtime: selectedRuntime
        )
    }

    /// Model used for AI validation checks
    var validationModel: String = "claude-haiku-4-5-20251001"

    var runtimeReadinessService = RuntimeReadinessService()
    /// Remembers a recent fully-ready launch verdict. Nil unless production
    /// composition opts in (`AppRuntimeController`), so tests never share one.
    var launchReadinessCache: RuntimeLaunchReadinessCache?
    /// Backs the capability-prerequisite preflight (e.g. `gh auth status`
    /// for the GitHub capability). A fresh `PreflightCache` is constructed
    /// from this per launch (see the call site below) so a retry after the
    /// user fixes a CLI/auth issue always re-probes instead of replaying a
    /// stale cached failure. Scenario tests swap this for a checker wired
    /// to `InstantSuccessBinaryRunner` so the check never shells out to
    /// real host CLIs.
    var environmentHealthChecker = EnvironmentHealthChecker.runEnvironment()
    var imageReadinessChecker: any DockerImageReadinessChecking = DockerImageReadinessService() // scenario tests swap it: not every Mac has Docker
#if DEBUG
    var connectorPreflightOverrideForTesting: (() async -> Bool)?
#endif
    /// Whether an MCP stdio server's resolved command path is executable
    /// (e.g. ~/.astra/tools/astra-host-control for the GitHub host-control
    /// server). Scenario tests override this so the capability preflight
    /// never depends on ASTRA's bundled tools being installed on the
    /// machine running the test.
    var mcpServerExecutableIsResolvable: (String) -> Bool = {
        FileManager.default.isExecutableFile(atPath: $0)
    }
    /// Resolves a bare MCP server command name via PATH, mirroring
    /// `RuntimePathResolver.detectExecutablePath` in production.
    var mcpServerExecutableDetector: (String) -> String = {
        RuntimePathResolver.detectExecutablePath(named: $0)
    }
    /// Maximum execution time in seconds (10 minutes default)
    var timeoutSeconds: TimeInterval = 600
    /// Wall-clock ceiling on one provider run, net of managed-job time.
    var maxRunSeconds: TimeInterval = RuntimeProgressSignals.defaultMaxRunSeconds

    /// Permission policy applied to CLI runs. Review/restricted is the safe default;
    /// the composer security gate can opt into autonomous runs for trusted work.
    var skipPermissions: Bool = false
    var permissionPolicy: PermissionPolicy = .restricted

    /// Routes provider permission prompts through ASTRA mid-run (stdio control
    /// protocol) for providers that support it, instead of failing the run and
    /// relaunching after approval.
    var liveApprovalsEnabled: Bool = true

    /// Builds the coordinator a write the agent asks for in Auto is sent
    /// through, and the service a requested review is posted through. Nil uses
    /// the real ones; tests inject fakes to prove what would have gone out
    /// without reaching a network.
    var connectorMutationCoordinatorFactory: (@MainActor (ModelContext) -> ConnectorMutationCoordinator)?
    var gitHubReviewPublicationServiceFactory: (@MainActor (ModelContext) -> GitHubReviewPublicationService)?
}
