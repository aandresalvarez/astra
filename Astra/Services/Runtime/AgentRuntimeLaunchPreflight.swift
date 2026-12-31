import Foundation
import SwiftData
import ASTRACore
import ASTRAModels
import ASTRAPersistence

struct AgentRuntimeLaunchPreflightResult: Sendable, Equatable {
    enum Status: String, Sendable {
        case taskFolderPrepared
        case taskFolderCreateFailed
        case runtimeReadinessPassed
        case runtimeReadinessFailed
        case credentialProjectionPassed
        case credentialProjectionFailed
        case remoteWorkspacePreflightPassed
        case capabilityRuntimeResourcesPassed
        case capabilityRuntimeResourcesMissing
        case connectorPreflightPassed
        case connectorPreflightFailed
        case connectorCredentialApprovalRequired
        case dockerImageAvailabilityPassed
        case dockerImageAvailabilityFailed
    }

    var status: Status
    var phase: RunPhase
    var reason: String?
    var detail: String?
    var auditFields: [String: String]
    /// The local Docker endpoint the image check ran against, for a container launch.
    var localDockerEndpoint: String? = nil

    var didPass: Bool {
        switch status {
        case .taskFolderPrepared,
             .runtimeReadinessPassed,
             .credentialProjectionPassed,
             .remoteWorkspacePreflightPassed,
             .capabilityRuntimeResourcesPassed,
             .connectorPreflightPassed,
             .dockerImageAvailabilityPassed:
            return true
        case .taskFolderCreateFailed,
             .runtimeReadinessFailed,
             .credentialProjectionFailed,
             .capabilityRuntimeResourcesMissing,
             .connectorPreflightFailed,
             .connectorCredentialApprovalRequired,
             .dockerImageAvailabilityFailed:
            return false
        }
    }
}

@MainActor
enum AgentRuntimeLaunchPreflight {
    static func prepareTaskFolderForLaunchResult(
        _ task: AgentTask,
        modelContext: ModelContext,
        phase: RunPhase
    ) -> AgentRuntimeLaunchPreflightResult {
        do {
            let folder = try TaskWorkspaceAccess(task: task).ensureTaskFolder()
            let fields = [
                "event": "task_folder_prepared",
                "phase": phase.rawValue,
                "folder_available": String(!folder.isEmpty),
                "result": AgentRuntimeLaunchPreflightResult.Status.taskFolderPrepared.rawValue
            ]
            AppLogger.audit(.taskStarted, category: "Worker", taskID: task.id, fields: fields, level: .debug)
            return AgentRuntimeLaunchPreflightResult(
                status: .taskFolderPrepared,
                phase: phase,
                reason: nil,
                detail: folder,
                auditFields: fields
            )
        } catch {
            let reason = "task_folder_create_failed"
            let fields = [
                "reason": reason,
                "phase": phase.rawValue,
                "error_type": String(describing: type(of: error)),
                "error_description": error.localizedDescription,
                "result": AgentRuntimeLaunchPreflightResult.Status.taskFolderCreateFailed.rawValue
            ]
            AppLogger.audit(.taskFailed, category: "Worker", taskID: task.id, fields: fields, level: .error)
            let now = Date()
            TaskStateMachine.failFromRuntime(task, modelContext: modelContext, at: now)
            modelContext.insert(TaskEvent(
                task: task,
                type: "error",
                payload: "ASTRA could not create this task's output folder before launching the agent: \(error.localizedDescription)"
            ))
            WorkspacePersistenceCoordinator.saveAndAutoExport(workspace: task.workspace, modelContext: modelContext)
            return AgentRuntimeLaunchPreflightResult(
                status: .taskFolderCreateFailed,
                phase: phase,
                reason: reason,
                detail: error.localizedDescription,
                auditFields: fields
            )
        }
    }

    static func prepareTaskFolderForLaunch(
        _ task: AgentTask,
        modelContext: ModelContext,
        phase: RunPhase
    ) -> Bool {
        prepareTaskFolderForLaunchResult(task, modelContext: modelContext, phase: phase).didPass
    }

    /// Fails the run before launch when the runtime's executable is missing.
    /// Extracted from the worker so the failure bookkeeping (audit, run
    /// status, stop reason, task state, user-facing event) lives with the
    /// other launch preflights.
    static func preflightExecutableBeforeLaunch(
        task: AgentTask,
        run: TaskRun,
        adapter: any AgentRuntimeAdapter,
        executablePath: String,
        runtime: String,
        modelContext: ModelContext
    ) -> Bool {
        guard !FileManager.default.isExecutableFile(atPath: executablePath) else { return true }
        AppLogger.audit(.taskFailed, category: "Worker", taskID: task.id, fields: [
            "reason": adapter.missingExecutableAuditReason(),
            "runtime": runtime
        ], level: .error)
        run.status = .failed
        run.completedAt = Date()
        if let stopReason = adapter.missingExecutableStopReason() {
            run.typedStopReason = TaskRunStopReason.custom(stopReason)
        }
        TaskStateMachine.failFromRuntime(task, modelContext: modelContext, at: run.completedAt ?? Date())
        let event = TaskEvent(task: task, eventType: TaskEventTypes.System.error,
            payload: adapter.missingExecutableMessage(executablePath: executablePath), run: run)
        modelContext.insert(event)
        return false
    }

    /// Provider-boundary abort for an unpersisted turn-running state: fail
    /// the run before any provider work so a restart can safely replay the
    /// turn. The worker's `finishRuntime` defer then terminalizes the
    /// request from the failed run.
    static func failLaunchForUnpersistedTurnState(
        run: TaskRun,
        task: AgentTask,
        modelContext: ModelContext
    ) {
        AppLogger.audit(.taskFailed, category: "Worker", taskID: task.id, fields: [
            "reason": "turn_running_persist_failed",
            "runtime": run.runtimeID ?? "unknown"
        ], level: .error)
        run.status = .failed
        run.completedAt = Date()
        run.typedStopReason = TaskRunStopReason.custom("turn_running_persist_failed")
        TaskStateMachine.failFromRuntime(task, modelContext: modelContext, at: run.completedAt ?? Date())
        modelContext.insert(TaskEvent(
            task: task,
            eventType: TaskEventTypes.System.error,
            payload: "Couldn't start this run — the saved message state could not be persisted. Try again in a moment.",
            run: run
        ))
    }

    static func preflightConnectorsBeforeLaunchResult(
        task: AgentTask,
        run: TaskRun,
        modelContext: ModelContext,
        phase: RunPhase,
        contextText: String,
        permissionPolicy: PermissionPolicy = .restricted,
        executionPolicy: AgentRuntimeExecutionPolicy = .default,
        capabilityResolutionSnapshot: TaskCapabilityResolutionSnapshot? = nil,
        precomputedRuntimeRequirements: TaskRuntimeRequirementSet? = nil,
        runtimeConfiguration: AgentRuntimeConfiguration? = nil,
        secretStore: SecretStore = KeychainSecretStore(),
        preflightCache: PreflightCache = PreflightCache(),
        capabilityWorkingDirectory: String? = nil,
        mcpDetectExecutable: (String) -> String = { RuntimePathResolver.detectExecutablePath(named: $0) },
        mcpIsExecutableFile: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) },
        persistAutoCredentialGrant: @MainActor (AgentTask, ModelContext) -> Bool = { task, modelContext in
            WorkspacePersistenceCoordinator.saveAndAutoExport(workspace: task.workspace, modelContext: modelContext)
        }
    ) async -> AgentRuntimeLaunchPreflightResult {
        let effectivePermissionPolicy = executionPolicy.permissionPolicy(default: permissionPolicy)
        if effectivePermissionPolicy == .autonomous {
            // A connector offer an earlier run left is answered, not dropped:
            // Auto allows it for the task, saved before the launch can expose
            // it, or rolled back with the offer left open.
            let grantedOfferCount = AutoConnectorOfferGrant.grantOpenOffers(
                task: task, run: run, runtime: registeredLaunchRuntime(task: task, run: run),
                modelContext: modelContext, persist: persistAutoCredentialGrant
            )
            let closedRequestCount = grantedOfferCount + TaskRuntimePermissionOpenRequestStore
                .closeRequestsAuthorizedByAutonomousPolicy(for: task)
            if closedRequestCount > 0 {
                let requestNoun = closedRequestCount == 1 ? "request" : "requests"
                task.updatedAt = Date()
                modelContext.insert(TaskEvent(
                    task: task,
                    eventType: TaskEventTypes.System.info,
                    payload: "Auto mode superseded \(closedRequestCount) pending provider permission \(requestNoun). Sandbox path approvals remain explicit.",
                    run: run
                ))
                AppLogger.audit(.connectorTested, category: "Worker", taskID: task.id, fields: [
                    "source": "auto_permission_reconciliation",
                    "phase": phase.rawValue,
                    "closed_request_count": String(closedRequestCount),
                    "result": "provider_requests_superseded"
                ])
            }
        }
        let resolutionSnapshot = capabilityResolutionSnapshot ?? TaskCapabilityResolutionSnapshot.capture(
            for: task,
            providerLaunchContextText: contextText,
            additionalCredentialGrants: executionPolicy.permissionGrantsOverride ?? [],
            turnIntentSnapshot: executionPolicy.turnIntentSnapshot,
            runtime: run.runtimeID.flatMap(AgentRuntimeID.init(rawValue:))
        )
        let capabilityResult = await preflightCapabilitiesBeforeLaunchResultWithPrerequisiteChecks(
            task: task,
            run: run,
            modelContext: modelContext,
            phase: phase,
            contextText: contextText,
            preflightCache: preflightCache,
            capabilityWorkingDirectory: capabilityWorkingDirectory,
            capabilityResolutionSnapshot: resolutionSnapshot,
            precomputedRuntimeRequirements: precomputedRuntimeRequirements,
            mcpDetectExecutable: mcpDetectExecutable,
            mcpIsExecutableFile: mcpIsExecutableFile,
            runtimeProfile: runtimeProfileProvider(runtimeConfiguration)
        )
        guard capabilityResult.didPass else {
            return capabilityResult
        }

        let fullContext = [
            task.goal,
            task.title,
            contextText
        ].joined(separator: "\n")
        let scopedConnectors = resolutionSnapshot.providerLaunch.connectors
        // Service-agnostic credential presence check. Non-blocking — the
        // agent may not need every projected connector — but a connector
        // with declared, unloadable credentials must not fail silently.
        let exposurePolicy = ConnectorRuntimeProjection.CredentialExposurePolicy.approvedLabels(
            Set(TaskRuntimePermissionGrants.approvedCredentialLabels(
                for: task,
                runtime: run.runtimeID.flatMap(AgentRuntimeID.init(rawValue:)),
                additionalGrants: executionPolicy.permissionGrantsOverride ?? []
            ))
        )
        let credentialProjection = ConnectorRuntimeProjection(
            connectors: scopedConnectors,
            secretStore: secretStore,
            credentialExposurePolicy: exposurePolicy
        )
        let missingCredentials = credentialProjection
            .missingCredentialKeysByConnector()
        if !missingCredentials.isEmpty {
            var warningFields = CapabilityAudit.taskContextFields(
                source: "connector_credential_preflight",
                task: task,
                scope: .providerLaunch(contextText: contextText)
            )
            warningFields["phase"] = phase.rawValue
            warningFields["result"] = "credentials_missing"
            warningFields["connector_names"] = CapabilityAudit.compactNames(missingCredentials.map(\.connector.name))
            warningFields["missing_key_names"] = missingCredentials
                .flatMap(\.missingKeys)
                .sorted()
                .joined(separator: ",")
            AppLogger.audit(.connectorTested, category: "Worker", taskID: task.id, fields: warningFields, level: .warning, fieldMaxLength: 240)
        }
        // Every unapproved connector in one request, never one per launch: an
        // approval must cover the whole launch, or the next launch pauses on a
        // connector the user was never shown.
        if let credentialRequest = ConnectorRuntimeProjection.CredentialApprovalRequest.merged(
            credentialProjection.unapprovedCredentialApprovalRequests()
        ) {
            let autoGrant: AutoCredentialGrant = ExternalActionPolicy.asksUser(
                for: .connectorCredentialUse,
                level: effectivePermissionPolicy.agentPolicyLevel
            ) ? .notScopable : grantConnectorCredentialsForAuto(
                task: task,
                run: run,
                modelContext: modelContext,
                phase: phase,
                credentialRequest: credentialRequest,
                persist: persistAutoCredentialGrant
            )
            switch autoGrant {
            case .granted:
                break
            case .notScopable:
                return finishPreLaunchCredentialApprovalRequest(
                    task: task,
                    run: run,
                    modelContext: modelContext,
                    phase: phase,
                    credentialRequest: credentialRequest
                )
            case .notPersisted:
                // Credentials are never used under an authorization the store
                // does not hold: the grant was rolled back, and the run stops.
                let reason = "auto_credential_grant_unpersisted"
                finishPreLaunchFailure(
                    task: task,
                    run: run,
                    modelContext: modelContext,
                    reason: reason,
                    payload: "Couldn't start this run — ASTRA could not save that Auto allowed "
                        + "\(credentialRequest.connectorName), so nothing used its credentials. Try again in a moment."
                )
                return AgentRuntimeLaunchPreflightResult(
                    status: .connectorPreflightFailed,
                    phase: phase,
                    reason: reason,
                    detail: credentialRequest.displayName,
                    auditFields: ["source": "connector_credential_egress", "phase": phase.rawValue, "result": reason]
                )
            }
        }
        let connectors = ConnectorPreflightService.connectorsRequiringPreflight(
            from: scopedConnectors,
            contextText: fullContext
        )
        let traceID = AuditTrace.make("connector-preflight")
        var preflightFields = CapabilityAudit.taskContextFields(
            source: "connector_preflight_candidates",
            task: task,
            scope: .providerLaunch(contextText: contextText)
        )
        preflightFields["trace_id"] = traceID
        preflightFields["phase"] = phase.rawValue
        preflightFields["preflight_connector_count"] = String(connectors.count)
        AppLogger.audit(.capabilityChatContext, category: "Worker", taskID: task.id, fields: preflightFields, level: .debug, fieldMaxLength: 240)

        guard let issue = await ConnectorPreflightService.firstBlockingIssue(
            connectors: connectors,
            store: secretStore,
            contextText: fullContext,
            workspaceID: task.workspace?.id,
            traceID: traceID
        ) else {
            let resultFields = [
                "source": "task_preflight",
                "trace_id": traceID,
                "phase": phase.rawValue,
                "workspace_id": task.workspace?.id.uuidString ?? "none",
                "result": "preflight_passed",
                "diagnostic_result": AgentRuntimeLaunchPreflightResult.Status.connectorPreflightPassed.rawValue,
                "connector_count": String(connectors.count),
                "connector_names": CapabilityAudit.compactNames(connectors.map(\.name))
            ]
            if !connectors.isEmpty {
                AppLogger.audit(.connectorTested, category: "Worker", taskID: task.id, fields: resultFields, level: .info, fieldMaxLength: 240)
            }
            return AgentRuntimeLaunchPreflightResult(
                status: .connectorPreflightPassed,
                phase: phase,
                reason: nil,
                detail: nil,
                auditFields: resultFields
            )
        }

        var fields = issue.auditFields
        fields["trace_id"] = traceID
        fields["phase"] = phase.rawValue
        fields["diagnostic_result"] = AgentRuntimeLaunchPreflightResult.Status.connectorPreflightFailed.rawValue
        AppLogger.audit(.connectorTested, category: "Worker", taskID: task.id, fields: fields, level: .error)

        let message = """
        \(issue.connectorName) connector check failed before the agent ran:

        \(issue.message)

        Fix this connector in Manage Capabilities, then retry the task. ASTRA stopped here so the agent does not guess about Jira permissions from partial API results.
        """
        finishPreLaunchFailure(
            task: task,
            run: run,
            modelContext: modelContext,
            reason: "connector_preflight_failed",
            payload: message,
            capabilityStop: .connection(issue, connectors: connectors, workspace: task.workspace)
        )
        return AgentRuntimeLaunchPreflightResult(
            status: .connectorPreflightFailed,
            phase: phase,
            reason: "connector_preflight_failed",
            detail: issue.message,
            auditFields: fields
        )
    }

    enum AutoCredentialGrant: Equatable {
        case granted
        /// The broker would not scope the grant to the task; asking is the only
        /// way left to give the user the decision.
        case notScopable
        /// The grant could not be saved and was rolled back.
        case notPersisted
    }

    /// Auto asks nothing, so the connectors this launch needs are allowed for
    /// the task exactly as "Allow for this task" would allow them, and the chat
    /// says so. The credentials stay where they were: in the Keychain, and
    /// behind the broker for brokered connectors. The grant must be durable
    /// before the launch goes on: an authorization only the `ModelContext`
    /// holds is rolled back rather than used.
    private static func grantConnectorCredentialsForAuto(
        task: AgentTask,
        run: TaskRun,
        modelContext: ModelContext,
        phase: RunPhase,
        credentialRequest: ConnectorRuntimeProjection.CredentialApprovalRequest,
        persist: @MainActor (AgentTask, ModelContext) -> Bool
    ) -> AutoCredentialGrant {
        let grantsBefore = task.runtimePermissionGrantsJSON
        let eventsBefore = TaskHistoryRead.Mark(task)
        let request = PermissionRequest.connectorCredentials(
            connectorID: credentialRequest.connectorID,
            displayName: credentialRequest.displayName,
            labels: credentialRequest.labels
        )
        let runtime = registeredLaunchRuntime(task: task, run: run)
        let granted = TaskRuntimePermissionGrants.record(
            grants: PermissionBroker.approvalGrants(for: request),
            providerID: runtime,
            task: task,
            modelContext: modelContext,
            source: "auto_policy"
        )
        AppLogger.audit(.connectorTested, category: "Worker", taskID: task.id, fields: [
            "source": "connector_credential_egress",
            "phase": phase.rawValue,
            "runtime": runtime.rawValue,
            "connector_name": credentialRequest.connectorName,
            "credential_label_count": String(credentialRequest.labels.count),
            "granted_count": String(granted.count),
            "result": granted.isEmpty ? "auto_policy_grant_refused" : "auto_policy_granted"
        ], level: granted.isEmpty ? .warning : .info, fieldMaxLength: 240)
        guard !granted.isEmpty else { return .notScopable }
        let several = ConnectorRuntimeProjection.connectorIDs(inCredentialLabels: credentialRequest.labels).count > 1
        modelContext.insert(TaskEvent(
            task: task,
            eventType: TaskEventTypes.System.info,
            payload: "Auto allowed \(credentialRequest.connectorName) to use \(several ? "their" : "its") saved credentials for this task.",
            run: run
        ))
        guard persist(task, modelContext) else {
            task.runtimePermissionGrantsJSON = grantsBefore
            for event in eventsBefore.added(to: task) {
                modelContext.delete(event)
            }
            AppLogger.audit(.connectorTested, category: "Worker", taskID: task.id, fields: [
                "source": "connector_credential_egress",
                "phase": phase.rawValue,
                "result": "auto_policy_grant_unpersisted"
            ], level: .error)
            return .notPersisted
        }
        return .granted
    }

    private static func finishPreLaunchCredentialApprovalRequest(
        task: AgentTask,
        run: TaskRun,
        modelContext: ModelContext,
        phase: RunPhase,
        credentialRequest: ConnectorRuntimeProjection.CredentialApprovalRequest
    ) -> AgentRuntimeLaunchPreflightResult {
        let request = PermissionRequest.connectorCredentials(
            connectorID: credentialRequest.connectorID,
            displayName: credentialRequest.displayName,
            labels: credentialRequest.labels
        )
        let grants = PermissionBroker.approvalGrants(for: request)
        let runtime = registeredLaunchRuntime(task: task, run: run)
        let payload = TaskPermissionContinuation.attach(PermissionBroker.approvalPayloadString(
            providerID: runtime,
            request: request,
            reason: "A connector's saved credentials need your first-use approval before ASTRA uses them for this task.",
            providerDetail: credentialRequest.displayName,
            grants: grants
        ), continuation: TaskPermissionContinuation.capture(task: task, run: run, modelContext: modelContext))
        let connectorIDs = ConnectorRuntimeProjection.connectorIDs(inCredentialLabels: credentialRequest.labels)
        let fields: [String: String] = [
            "source": "connector_credential_egress",
            "phase": phase.rawValue,
            "runtime": runtime.rawValue,
            "connector_id": credentialRequest.connectorID.uuidString,
            "connector_ids": connectorIDs.map(\.uuidString).joined(separator: ","),
            "connector_count": String(max(connectorIDs.count, 1)),
            "connector_name": credentialRequest.connectorName,
            "credential_label_count": String(credentialRequest.labels.count),
            "diagnostic_result": AgentRuntimeLaunchPreflightResult.Status.connectorCredentialApprovalRequired.rawValue,
            "result": "approval_required"
        ]
        run.status = .failed
        run.typedStopReason = .permissionApprovalRequired
        run.completedAt = Date()
        TaskStateMachine.pauseForRuntimePermission(task, modelContext: modelContext, at: run.completedAt ?? Date())
        TaskRuntimePermissionOpenRequestStore.recordOpenRequest(payload: payload, task: task)
        modelContext.insert(TaskEvent(
            task: task,
            eventType: TaskEventTypes.Tool.permissionApprovalRequested,
            payload: payload,
            run: run
        ))
        AppLogger.audit(.workerBlocked, category: "Worker", taskID: task.id, fields: fields, level: .warning, fieldMaxLength: 240)
        WorkspacePersistenceCoordinator.saveAndAutoExport(workspace: task.workspace, modelContext: modelContext)
        return AgentRuntimeLaunchPreflightResult(
            status: .connectorCredentialApprovalRequired,
            phase: phase,
            reason: TaskRunStopReason.permissionApprovalRequired.rawValue,
            detail: credentialRequest.displayName,
            auditFields: fields
        )
    }

    static func preflightConnectorsBeforeLaunch(
        task: AgentTask,
        run: TaskRun,
        modelContext: ModelContext,
        phase: RunPhase,
        contextText: String,
        permissionPolicy: PermissionPolicy = .restricted,
        executionPolicy: AgentRuntimeExecutionPolicy = .default,
        capabilityResolutionSnapshot: TaskCapabilityResolutionSnapshot? = nil,
        precomputedRuntimeRequirements: TaskRuntimeRequirementSet? = nil,
        runtimeConfiguration: AgentRuntimeConfiguration? = nil,
        secretStore: SecretStore = KeychainSecretStore(),
        preflightCache: PreflightCache = PreflightCache(),
        capabilityWorkingDirectory: String? = nil,
        mcpDetectExecutable: (String) -> String = { RuntimePathResolver.detectExecutablePath(named: $0) },
        mcpIsExecutableFile: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }
    ) async -> Bool {
        await preflightConnectorsBeforeLaunchResult(
            task: task,
            run: run,
            modelContext: modelContext,
            phase: phase,
            contextText: contextText,
            permissionPolicy: permissionPolicy,
            executionPolicy: executionPolicy,
            capabilityResolutionSnapshot: capabilityResolutionSnapshot,
            precomputedRuntimeRequirements: precomputedRuntimeRequirements,
            runtimeConfiguration: runtimeConfiguration,
            secretStore: secretStore,
            preflightCache: preflightCache,
            capabilityWorkingDirectory: capabilityWorkingDirectory,
            mcpDetectExecutable: mcpDetectExecutable,
            mcpIsExecutableFile: mcpIsExecutableFile
        ).didPass
    }

    static func preflightRemoteWorkspaceBeforeLaunchResult(
        task: AgentTask,
        run: TaskRun,
        modelContext: ModelContext,
        phase: RunPhase,
        runtime: AgentRuntimeID
    ) -> AgentRuntimeLaunchPreflightResult {
        let buildInfo = AppBuildInfo.current
        var fields = buildInfo.auditFields
        fields.merge([
            "source": "remote_workspace_preflight",
            "phase": phase.rawValue,
            "runtime": runtime.rawValue,
            "diagnostic_result": AgentRuntimeLaunchPreflightResult.Status.remoteWorkspacePreflightPassed.rawValue
        ]) { _, new in new }

        guard let workspace = task.workspace else {
            fields["result"] = "no_workspace"
            return AgentRuntimeLaunchPreflightResult(
                status: .remoteWorkspacePreflightPassed,
                phase: phase,
                reason: nil,
                detail: nil,
                auditFields: fields
            )
        }

        let hasStoredConnections = SSHConnectionManager.hasStoredConnections(workspacePath: workspace.primaryPath)
        fields["workspace_id"] = workspace.id.uuidString
        fields["has_stored_ssh_connections"] = String(hasStoredConnections)
        guard hasStoredConnections else {
            fields["result"] = "no_ssh_connections"
            return AgentRuntimeLaunchPreflightResult(
                status: .remoteWorkspacePreflightPassed,
                phase: phase,
                reason: nil,
                detail: nil,
                auditFields: fields
            )
        }

        let connections = LaunchSSHConnectionSnapshot.connections(for: task)
        let names = connections.map { displayName(for: $0) }
        let aliasNames = connections
            .map(\.configAlias)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        fields["result"] = "ssh_connections_detected"
        fields["ssh_connection_count"] = String(connections.count)
        fields["ssh_connection_names"] = CapabilityAudit.compactNames(names)
        fields["ssh_config_alias_count"] = String(aliasNames.count)
        fields["ssh_config_aliases"] = CapabilityAudit.compactNames(aliasNames)
        fields["provider_path_access_expected"] = "true"

        AppLogger.audit(
            .remoteWorkspacePreflight,
            category: "Worker",
            taskID: task.id,
            fields: fields,
            level: .info,
            fieldMaxLength: 240
        )

        // A check that passed is diagnostic context: it goes to the log above,
        // not into the conversation, where it would repeat on every turn.

        return AgentRuntimeLaunchPreflightResult(
            status: .remoteWorkspacePreflightPassed,
            phase: phase,
            reason: nil,
            detail: names.joined(separator: ", "),
            auditFields: fields
        )
    }

    static func preflightRemoteWorkspaceBeforeLaunch(
        task: AgentTask,
        run: TaskRun,
        modelContext: ModelContext,
        phase: RunPhase,
        runtime: AgentRuntimeID
    ) -> Bool {
        preflightRemoteWorkspaceBeforeLaunchResult(
            task: task,
            run: run,
            modelContext: modelContext,
            phase: phase,
            runtime: runtime
        ).didPass
    }

    static func preflightRuntimeReadinessBeforeLaunchResult(
        task: AgentTask,
        run: TaskRun,
        modelContext: ModelContext,
        phase: RunPhase,
        report: RuntimeReadinessReport,
        cachedAge: TimeInterval? = nil
    ) -> AgentRuntimeLaunchPreflightResult {
        let blockedChecks = report.checks.filter { $0.state == .blocked }
        let warningChecks = report.checks.filter { $0.state == .warning }
        let runtime = registeredLaunchRuntime(task: task, run: run)
        var fields: [String: String] = [
            "source": "runtime_readiness_preflight",
            "phase": phase.rawValue,
            "runtime": runtime.rawValue,
            "readiness_state": report.state.rawValue,
            "blocked_check_count": String(blockedChecks.count)
        ]
        if let cachedAge {
            fields["readiness_source"] = "cache"
            fields["readiness_cache_age_s"] = String(Int(cachedAge))
        }
        if !warningChecks.isEmpty {
            // An unanswered probe proceeds to launch, so say so where a later
            // provider failure can be traced back to it.
            fields["warning_check_ids"] = warningChecks.map(\.id).joined(separator: ",")
            fields["warning_detail"] = warningChecks[0].detail
        }

        guard let blocked = blockedChecks.first else {
            fields["diagnostic_result"] = AgentRuntimeLaunchPreflightResult.Status.runtimeReadinessPassed.rawValue
            AppLogger.audit(
                .taskStarted,
                category: "Worker",
                taskID: task.id,
                fields: fields,
                level: warningChecks.isEmpty ? .debug : .warning
            )
            return AgentRuntimeLaunchPreflightResult(
                status: .runtimeReadinessPassed,
                phase: phase,
                reason: nil,
                detail: nil,
                auditFields: fields
            )
        }

        fields["diagnostic_result"] = AgentRuntimeLaunchPreflightResult.Status.runtimeReadinessFailed.rawValue
        fields["blocked_check_id"] = blocked.id
        fields["blocked_check_title"] = blocked.title
        let message = runtimeReadinessFailureMessage(blocked)
        finishPreLaunchFailure(
            task: task,
            run: run,
            modelContext: modelContext,
            reason: "runtime_readiness_failed",
            payload: message
        )
        return AgentRuntimeLaunchPreflightResult(
            status: .runtimeReadinessFailed,
            phase: phase,
            reason: "runtime_readiness_failed",
            detail: blocked.detail,
            auditFields: fields
        )
    }

    static func preflightRuntimeReadinessBeforeLaunch(
        task: AgentTask,
        run: TaskRun,
        modelContext: ModelContext,
        phase: RunPhase,
        configuration: RuntimeReadinessConfiguration,
        readinessService: RuntimeReadinessService = RuntimeReadinessService(),
        verdictCache: RuntimeLaunchReadinessCache? = nil
    ) async -> Bool {
        let cached = await verdictCache?.hit(for: configuration)
        // Uncached checks (Copilot's home) are left out here: they are decided
        // on the final launch plan (`guardedSandboxedPlan`), which alone knows
        // the task's environment, sandbox boundary and container placement.
        let report: RuntimeReadinessReport
        if let cached {
            report = cached.report.cacheable
        } else {
            report = await readinessService.checkDescriptor(configuration: configuration).cacheable
            await verdictCache?.record(report, for: configuration)
        }
        return preflightRuntimeReadinessBeforeLaunchResult(
            task: task,
            run: run,
            modelContext: modelContext,
            phase: phase,
            report: report,
            cachedAge: cached?.age
        ).didPass
    }

    static func preflightCredentialProjectionBeforeLaunchResult(
        task: AgentTask,
        run: TaskRun,
        modelContext: ModelContext,
        phase: RunPhase,
        codeDirectory: String,
        lease: [TaskResourceLockClaim]? = nil,
        workspaceAccess: TaskExecutionResourceAccess = .exclusive,
        request: TaskTurnRequest? = nil,
        launchTask: AgentTask? = nil,
        inputPaths: [String] = [],
        homeDirectoryPath: String = FileManager.default.homeDirectoryForCurrentUser.path,
        fileManager: FileManager = .default
    ) -> AgentRuntimeLaunchPreflightResult {
        let runtime = registeredLaunchRuntime(task: task, run: run)
        ContainerCredentialLaunchGate.keepDeclinedOut(task: task, launchTask: launchTask, homeDirectoryPath: homeDirectoryPath)
        if let stopped = ContainerCredentialLaunchGate.stopForDeclinedCheckout(
            task: task, launchTask: launchTask, run: run, codeDirectory: codeDirectory, modelContext: modelContext,
            phase: phase, homeDirectoryPath: homeDirectoryPath
        ) { return stopped }
        var report = ExecutionEnvironmentCredentialReadinessService.evaluate(
            task: task,
            codeDirectory: codeDirectory,
            homeDirectoryPath: homeDirectoryPath,
            fileManager: fileManager
        )
        if let question = ContainerCredentialLaunchGate.question(
            task: task, launchTask: launchTask, report: report, codeDirectory: codeDirectory, modelContext: modelContext,
            inputPaths: inputPaths, homeDirectoryPath: homeDirectoryPath, fileManager: fileManager
        ) {
            return ContainerCredentialLaunchGate.ask(
                question, task: task, run: run, runtime: runtime, modelContext: modelContext, phase: phase
            )
        }
        var fields = report.auditFields
        fields["phase"] = phase.rawValue
        fields["runtime"] = runtime.rawValue
        fields["diagnostic_result"] = report.shouldBlockLaunch
            ? AgentRuntimeLaunchPreflightResult.Status.credentialProjectionFailed.rawValue
            : AgentRuntimeLaunchPreflightResult.Status.credentialProjectionPassed.rawValue
        fields["result"] = report.shouldBlockLaunch ? "blocked" : "passed"

        if report.shouldBlockLaunch,
           autoProjectRequiredDockerCredentialsIfPossible(
               task: task,
               launchTask: launchTask,
               run: run,
               modelContext: modelContext,
               report: report,
               homeDirectoryPath: homeDirectoryPath,
               fileManager: fileManager
           ) {
            report = ExecutionEnvironmentCredentialReadinessService.evaluate(
                task: task,
                codeDirectory: codeDirectory,
                homeDirectoryPath: homeDirectoryPath,
                fileManager: fileManager
            )
            fields = report.auditFields
            fields["phase"] = phase.rawValue
            fields["runtime"] = runtime.rawValue
            fields["auto_projected_credentials"] = "true"
            fields["diagnostic_result"] = report.shouldBlockLaunch
                ? AgentRuntimeLaunchPreflightResult.Status.credentialProjectionFailed.rawValue
                : AgentRuntimeLaunchPreflightResult.Status.credentialProjectionPassed.rawValue
            fields["result"] = report.shouldBlockLaunch ? "blocked_after_auto_projection" : "auto_projected_and_passed"
            // The projection added a mount after the workspace-drift check ran.
            // Admission anticipates it; if the lease still does not cover it,
            // the launch stops rather than mount a folder nothing serializes.
            let unadmitted = TaskExecutionResourceClaimResolver.unadmittedMounts(
                lease: lease, task: task, workspaceAccess: workspaceAccess, request: request,
                homeDirectoryPath: homeDirectoryPath)
            if !unadmitted.isEmpty {
                fields["result"] = "auto_projected_mount_not_admitted"
                AppLogger.audit(.workerBlocked, category: "Worker", taskID: task.id, fields: fields, level: .error, fieldMaxLength: 240)
                finishPreLaunchFailure(
                    task: task, run: run, modelContext: modelContext,
                    reason: "execution_request_workspace_drift",
                    payload: "The task workspace changed after this run was submitted. Start a new run so ASTRA can acquire the correct workspace lock."
                )
                return AgentRuntimeLaunchPreflightResult(
                    status: .credentialProjectionFailed, phase: phase, reason: "execution_request_workspace_drift",
                    detail: unadmitted.joined(separator: ", "), auditFields: fields
                )
            }
        }

        guard !report.shouldBlockLaunch else {
            AppLogger.audit(.taskFailed, category: "Worker", taskID: task.id, fields: fields, level: .error, fieldMaxLength: 240)
            finishPreLaunchFailure(
                task: task,
                run: run,
                modelContext: modelContext,
                reason: TaskRunStopReason.credentialProjectionRequired.rawValue,
                payload: report.userMessage,
                capabilityStop: .containerSignIn
            )
            return AgentRuntimeLaunchPreflightResult(
                status: .credentialProjectionFailed,
                phase: phase,
                reason: TaskRunStopReason.credentialProjectionRequired.rawValue,
                detail: report.detail,
                auditFields: fields
            )
        }

        AppLogger.audit(.taskStarted, category: "Worker", taskID: task.id, fields: fields, level: .debug, fieldMaxLength: 240)
        return AgentRuntimeLaunchPreflightResult(
            status: .credentialProjectionPassed,
            phase: phase,
            reason: nil,
            detail: report.detail,
            auditFields: fields
        )
    }

    private static func autoProjectRequiredDockerCredentialsIfPossible(
        task: AgentTask,
        launchTask: AgentTask?,
        run: TaskRun,
        modelContext: ModelContext,
        report: ExecutionEnvironmentCredentialReadinessReport,
        homeDirectoryPath: String,
        fileManager: FileManager
    ) -> Bool {
        // The same test the question before this is asked on, so nothing is
        // connected here that the person was not asked about.
        guard let gcloudDirectory = ContainerCredentialLaunchGate.connectableGoogleFolder(
            report: report, homeDirectoryPath: homeDirectoryPath, fileManager: fileManager
        ) else { return false }

        var environment = DockerExecutionPlanner.resolveEnvironment(for: task)
        guard environment.isContainerized else { return false }

        var projections = environment.effectiveCredentialProjections
        projections.removeAll { $0.id == ExecutionEnvironmentCredentialProjection.gcpADCID }
        projections.append(ExecutionEnvironmentCredentialProjection.gcpADC(hostPath: gcloudDirectory))
        environment.setCredentialProjections(projections)

        guard let json = ExecutionEnvironmentStore.encodeSnapshot(environment) else {
            return false
        }
        task.executionEnvironmentSnapshotJSON = json
        // The launch works on a copy made before this, and mounts what the copy has.
        if let launchTask, launchTask !== task {
            var launched = DockerExecutionPlanner.resolveEnvironment(for: launchTask)
            launched.setCredentialProjections(projections)
            if launched.isContainerized, let copy = ExecutionEnvironmentStore.encodeSnapshot(launched) {
                launchTask.executionEnvironmentSnapshotJSON = copy
            }
        }
        task.updatedAt = Date()
        run.executionEnvironmentSnapshotJSON = json
        WorkspacePersistenceCoordinator.saveAndAutoExport(workspace: task.workspace, modelContext: modelContext)

        AppLogger.audit(.executionEnvironmentChanged, category: "Worker", taskID: task.id, fields: [
            "result": "auto_projected_required_docker_credentials",
            "credential_projection": ExecutionEnvironmentCredentialProjection.gcpADCID,
            "credential_projection_state": report.state.rawValue,
            "environment": environment.kind.rawValue,
            "environment_id": environment.id,
            "run_id": run.id.uuidString
        ], level: .info)
        return true
    }

    static func preflightDockerImageBeforeLaunchResult(
        task: AgentTask,
        run: TaskRun,
        modelContext: ModelContext,
        phase: RunPhase,
        imageReadinessChecker: any DockerImageReadinessChecking = DockerImageReadinessService(),
        localDockerEndpoint: @Sendable () async -> String? = { await DockerContextProbe.currentLocalEndpoint() },
        launchTask: AgentTask? = nil,
        isCancelled: @escaping @Sendable () -> Bool = { false }
    ) async -> AgentRuntimeLaunchPreflightResult {
        if let failed = await settleContainerImagePath(
            task: task, launchTask: launchTask, run: run, modelContext: modelContext, phase: phase, isCancelled: isCancelled
        ) { return failed }
        // Nothing after a Stop may fail the run or ask the person something.
        // The worker settles it.
        guard !isCancelled(), !Task.isCancelled, task.status != .cancelled else {
            return AgentRuntimeLaunchPreflightResult(
                status: .dockerImageAvailabilityFailed, phase: phase, reason: WorkspaceContainerProblem.cancelled.stopReason,
                detail: WorkspaceContainerProblem.cancelled.localizedDescription, auditFields: [:]
            )
        }
        // The image the launch will use: the admitted copy's.
        let environment = DockerExecutionPlanner.resolveEnvironment(for: launchTask ?? task)
        let runtime = registeredLaunchRuntime(task: task, run: run)
        var fields: [String: String] = [
            "source": "docker_image_availability_preflight",
            "phase": phase.rawValue,
            "runtime": runtime.rawValue,
            "execution_environment_kind": environment.kind.rawValue,
            "execution_environment_id": environment.id,
            "execution_environment_provider_placement": environment.effectiveProviderPlacement.rawValue,
            "workspace_command_placement": environment.workspaceCommandPlacement,
            "shell_route": environment.shellRouteRecord(for: AgentRuntimeCapabilityProfileService.defaultProfile(for: runtime))
        ]

        guard environment.isContainerized else {
            fields["result"] = "skipped_host_environment"
            fields["diagnostic_result"] = AgentRuntimeLaunchPreflightResult.Status.dockerImageAvailabilityPassed.rawValue
            AppLogger.audit(.taskStarted, category: "Worker", taskID: task.id, fields: fields, level: .debug)
            return AgentRuntimeLaunchPreflightResult(
                status: .dockerImageAvailabilityPassed,
                phase: phase,
                reason: nil,
                detail: "Host execution does not require a Docker image.",
                auditFields: fields
            )
        }

        guard let image = environment.image?.trimmingCharacters(in: .whitespacesAndNewlines),
              !image.isEmpty else {
            let reason = TaskRunStopReason.dockerImageUnavailable.rawValue
            fields["result"] = "missing_image_configuration"
            fields["diagnostic_result"] = AgentRuntimeLaunchPreflightResult.Status.dockerImageAvailabilityFailed.rawValue
            fields["stop_reason"] = reason
            let message = dockerImagePreflightFailureMessage(
                image: environment.image ?? environment.displayName,
                detail: "The selected Docker execution environment does not have an image configured.",
                remediation: "Choose where the task runs in the Environment box, then retry it."
            )
            AppLogger.audit(.taskFailed, category: "Worker", taskID: task.id, fields: fields, level: .error, fieldMaxLength: 240)
            finishPreLaunchFailure(
                task: task,
                run: run,
                modelContext: modelContext,
                reason: reason,
                payload: message,
                launchBlock: TaskRunLaunchBlockPayload(
                    kind: .dockerImageUnavailable,
                    title: "Docker image is not configured",
                    message: "The selected Docker execution environment does not have an image configured.",
                    remediation: "Choose where the task runs in the Environment box, then retry it."
                )
            )
            return AgentRuntimeLaunchPreflightResult(
                status: .dockerImageAvailabilityFailed,
                phase: phase,
                reason: reason,
                detail: message,
                auditFields: fields
            )
        }

        fields["container_image"] = image
        let readiness = await imageReadinessChecker.checkImageReadiness(image)
        // An image that is not here yet is not a problem: the launch builds or
        // downloads it (`WorkspaceContainerService`), on the Docker found now.
        if readiness.state == .missing, DockerWorkspaceMCPProjection.isEnabled(for: environment),
           let endpoint = await localDockerEndpoint() {
            fields["result"] = "image_prepared_at_launch"
            fields["diagnostic_result"] = AgentRuntimeLaunchPreflightResult.Status.dockerImageAvailabilityPassed.rawValue
            fields["docker_endpoint"] = "reported_local_socket"
            AppLogger.audit(.taskStarted, category: "Worker", taskID: task.id, fields: fields, level: .debug, fieldMaxLength: 240)
            return AgentRuntimeLaunchPreflightResult(
                status: .dockerImageAvailabilityPassed, phase: phase, reason: nil,
                detail: "The launch prepares the image.", auditFields: fields, localDockerEndpoint: endpoint
            )
        }
        switch readiness.state {
        case .ready:
            fields["result"] = "image_available"
            fields["diagnostic_result"] = AgentRuntimeLaunchPreflightResult.Status.dockerImageAvailabilityPassed.rawValue
            fields["container_image_id"] = readiness.imageID ?? "unknown"
            fields["docker_endpoint"] = readiness.localDockerEndpoint == nil ? "default_socket" : "reported_local_socket"
            AppLogger.audit(.taskStarted, category: "Worker", taskID: task.id, fields: fields, level: .debug, fieldMaxLength: 240)
            return AgentRuntimeLaunchPreflightResult(
                status: .dockerImageAvailabilityPassed,
                phase: phase,
                reason: nil,
                detail: readiness.imageID,
                auditFields: fields,
                localDockerEndpoint: readiness.localDockerEndpoint
            )
        case .listedButUnresolvable,
             .missing,
             .cliMissing,
             .daemonUnavailable,
             .unsafeRemoteContext,
             .invalidReference:
            let classification = dockerImagePreflightFailure(for: readiness)
            fields["result"] = classification.result
            fields["diagnostic_result"] = AgentRuntimeLaunchPreflightResult.Status.dockerImageAvailabilityFailed.rawValue
            fields["stop_reason"] = classification.reason.rawValue
            fields["error_description"] = classification.detail
            AppLogger.audit(.taskFailed, category: "Worker", taskID: task.id, fields: fields, level: .error, fieldMaxLength: 240)
            let message = dockerImagePreflightFailureMessage(
                image: image,
                detail: classification.detail,
                remediation: classification.remediation
            )
            finishPreLaunchFailure(
                task: task,
                run: run,
                modelContext: modelContext,
                reason: classification.reason.rawValue,
                payload: message,
                launchBlock: TaskRunLaunchBlockPayload(
                    kind: .dockerImageUnavailable,
                    title: readiness.state == .listedButUnresolvable
                        ? "Docker image tag needs repair"
                        : "Docker image is unavailable",
                    message: classification.detail,
                    remediation: classification.remediation,
                    dockerImage: image,
                    dockerImageID: readiness.imageID,
                    dockerReadinessState: readiness.state.rawValue
                )
            )
            return AgentRuntimeLaunchPreflightResult(
                status: .dockerImageAvailabilityFailed,
                phase: phase,
                reason: classification.reason.rawValue,
                detail: classification.detail,
                auditFields: fields
            )
        }
    }

    static func preflightCredentialProjectionBeforeLaunch(
        task: AgentTask,
        run: TaskRun,
        modelContext: ModelContext,
        phase: RunPhase,
        codeDirectory: String,
        lease: [TaskResourceLockClaim]? = nil,
        workspaceAccess: TaskExecutionResourceAccess = .exclusive,
        request: TaskTurnRequest? = nil,
        launchTask: AgentTask? = nil,
        inputPaths: [String] = []
    ) -> Bool {
        preflightCredentialProjectionBeforeLaunchResult(
            task: task,
            run: run,
            modelContext: modelContext,
            phase: phase,
            codeDirectory: codeDirectory,
            lease: lease,
            workspaceAccess: workspaceAccess,
            request: request,
            launchTask: launchTask,
            inputPaths: inputPaths
        ).didPass
    }

    static func preflightCapabilitiesBeforeLaunchResult(
        task: AgentTask,
        run: TaskRun,
        modelContext: ModelContext,
        phase: RunPhase,
        contextText: String = "",
        prerequisiteStatuses: [String: HealthStatus] = [:],
        capabilityResolutionSnapshot: TaskCapabilityResolutionSnapshot? = nil,
        // When the caller already ran this task through
        // AgentRuntimeLaunchRuntimeResolver.resolve(), pass its
        // TaskRuntimeRequirementSet so this preflight's host-control MCP
        // executable check reuses that single derivation instead of an
        // independently re-derived tool list. See
        // Tests/HostControlRequirementDerivationConsistencyTests.swift.
        precomputedRuntimeRequirements: TaskRuntimeRequirementSet? = nil,
        mcpDetectExecutable: (String) -> String = { RuntimePathResolver.detectExecutablePath(named: $0) },
        mcpIsExecutableFile: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) },
        runtimeProfile: (AgentRuntimeID) -> AgentRuntimeCapabilityProfile = {
            AgentRuntimeCapabilityProfileService.profile(for: $0, executablePath: "")
        }
    ) -> AgentRuntimeLaunchPreflightResult {
        let resolutionSnapshot = capabilityResolutionSnapshot ?? TaskCapabilityResolutionSnapshot.capture(
            for: task,
            providerLaunchContextText: contextText
        )
        let policyContext = task.workspace.map {
            CapabilityCatalogPolicyContext.workspaceUser(
                workspace: $0,
                approvalRecords: CapabilityApprovalStore().records()
            )
        }
        let packages = task.workspace.map { CapabilityRuntimeResourceMatcher.packageDefinitions(for: $0) } ?? []
        var issues = CapabilityRuntimeIntegrityService.issues(
            for: task,
            packages: packages,
            prerequisiteStatuses: prerequisiteStatuses,
            policyContext: policyContext,
            scope: .providerLaunch(contextText: contextText),
            capabilityResolutionSnapshot: resolutionSnapshot
        )
        if let workspace = task.workspace {
            var pluginIDs = Set(WorkspaceCapabilityActivation.enabledPluginIDs(of: workspace))
            pluginIDs.formUnion(resolutionSnapshot.fullInventory.behaviorSkills.compactMap(\.originPackageID))
            pluginIDs.formUnion(resolutionSnapshot.fullInventory.connectors.compactMap(\.originPackageID))
            pluginIDs.formUnion(resolutionSnapshot.fullInventory.localTools.compactMap(\.originPackageID))
            let names = Dictionary(packages.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
            issues += PluginOperationRuntimeAdmission.issues(in: workspace, pluginIDs: pluginIDs,
                names: names, modelContext: modelContext)
        }
        var fields = CapabilityAudit.taskContextFields(
            source: "capability_runtime_integrity",
            task: task,
            scope: .providerLaunch(contextText: contextText)
        )
        fields.merge(AppBuildInfo.current.auditFields) { _, new in new }
        fields["phase"] = phase.rawValue
        fields["result"] = issues.isEmpty ? "passed" : "missing_resources"
        for (key, value) in CapabilityRuntimeIntegrityService.summaryFields(for: issues) {
            fields[key] = value
        }
        // Usable but unproven — e.g. a slow-start CLI that gave no answer in
        // its budget. The launch goes ahead; the audit says what it skipped.
        let unverifiedPrerequisiteIDs = prerequisiteStatuses.compactMap { id, status -> String? in
            guard case .unverified = status else { return nil }
            return id
        }
        if !unverifiedPrerequisiteIDs.isEmpty {
            fields["unverified_prerequisites"] = CapabilityAudit.compactNames(unverifiedPrerequisiteIDs.sorted())
        }

        // MCP servers are materialized only for runtimes that support them;
        // for those, a stdio server whose command can't be resolved would
        // fail opaquely mid-run, so it blocks the launch here instead.
        let runtime = registeredLaunchRuntime(task: task, run: run)
        let mcpIssues: [MCPRuntimeProjection.PreflightIssue]
        if runtimeProfile(runtime).supportsTaskScopedMCPDelivery {
            let taskEnv = AgentRuntimeProcessRunner.scopedEnvironmentVariables(
                for: task,
                capabilityScope: resolutionSnapshot.providerLaunch,
                contextText: contextText,
                runtimeRequirements: precomputedRuntimeRequirements
            )
            var mcpServers = MCPRuntimeProjection.enabledServers(
                for: task.workspace,
                packages: CapabilityRuntimeResourceMatcher.packageDefinitions(for: task.workspace),
                approvalRecords: CapabilityApprovalStore().records()
            )
            let executionEnvironment = DockerExecutionPlanner.resolveEnvironment(for: task)
            if let workspaceServer = DockerWorkspaceMCPProjection.resolvedServer(
                task: task,
                environment: executionEnvironment,
                currentDirectory: TaskWorkspaceAccess(task: task).effectiveWorkspacePath,
                runID: run.id
            ) {
                mcpServers.append(workspaceServer)
            }
            // The host-control server is materialized for every tool the run
            // *offers*, but only a *required* tool may block a launch. An
            // offered-only route that cannot be delivered — the helper is not
            // installed on this machine — is dropped silently, exactly like a
            // runtime that cannot carry the transport at all. Blocking here
            // would let a capability the turn never asked for abort the run.
            let hostControlRequirements = precomputedRuntimeRequirements ?? TaskRuntimeRequirementSet.derive(
                task: task,
                capabilityResolutionSnapshot: resolutionSnapshot,
                executionEnvironment: executionEnvironment,
                browserBridgeRequired: resolutionSnapshot.providerLaunch.requiresBrowserBridge
            )
            if !hostControlRequirements.hostControlTools.isEmpty,
               let hostControlServer = HostControlPlaneMCPProjection.resolvedServer(
                task: task,
                environment: executionEnvironment,
                currentDirectory: TaskWorkspaceAccess(task: task).effectiveWorkspacePath,
                runID: run.id,
                taskEnvironment: taskEnv,
                contextText: contextText,
                capabilityScope: resolutionSnapshot.providerLaunch,
                precomputedRuntimeRequirements: precomputedRuntimeRequirements
            ) {
                mcpServers.append(hostControlServer)
            }
            if let browserServer = BrowserBridgeMCPProjection.resolvedServer(
                for: task,
                contextText: contextText,
                taskEnvironment: taskEnv
            ) {
                // Same rule as the host-control branch above, for the same
                // reason. `ASTRA_BROWSER_URL` follows reachability, so a
                // workspace with a bound Shelf endpoint materializes this
                // server on turns that never mention a browser; letting a
                // missing `astra-browser` helper reach `mcpIssues` would then
                // abort an unrelated Claude or Codex run. Only a *required*
                // bridge is worth failing a launch over — an offered one this
                // machine cannot deliver is dropped, exactly as a runtime that
                // cannot carry the transport at all drops it.
                let browserBridgeRequired = resolutionSnapshot.providerLaunch.requiresBrowserBridge
                let browserIssues = MCPRuntimeProjection.preflightIssues(
                    servers: [browserServer],
                    detectExecutable: mcpDetectExecutable,
                    isExecutableFile: mcpIsExecutableFile
                )
                if browserBridgeRequired || browserIssues.isEmpty {
                    mcpServers.append(browserServer)
                }
            }
            mcpIssues = MCPRuntimeProjection.preflightIssues(
                servers: mcpServers,
                detectExecutable: mcpDetectExecutable,
                isExecutableFile: mcpIsExecutableFile
            )
        } else {
            mcpIssues = []
        }
        if !mcpIssues.isEmpty {
            fields["result"] = "mcp_server_executable_missing"
            fields["mcp_issue_count"] = String(mcpIssues.count)
        }

        guard !issues.isEmpty || !mcpIssues.isEmpty else {
            fields["diagnostic_result"] = AgentRuntimeLaunchPreflightResult.Status.capabilityRuntimeResourcesPassed.rawValue
            AppLogger.audit(.capabilityRuntimeIntegrity, category: "Worker", taskID: task.id, fields: fields, level: .debug, fieldMaxLength: 240)
            return AgentRuntimeLaunchPreflightResult(
                status: .capabilityRuntimeResourcesPassed,
                phase: phase,
                reason: nil,
                detail: nil,
                auditFields: fields
            )
        }

        if issues.isEmpty {
            let detail = mcpIssues.map(\.message).joined(separator: "\n")
            fields["diagnostic_result"] = AgentRuntimeLaunchPreflightResult.Status.capabilityRuntimeResourcesMissing.rawValue
            AppLogger.audit(.capabilityRuntimeIntegrity, category: "Worker", taskID: task.id, fields: fields, level: .error, fieldMaxLength: 240)
            finishPreLaunchFailure(
                task: task,
                run: run,
                modelContext: modelContext,
                reason: "mcp_server_executable_missing",
                payload: detail,
                capabilityStop: .programs(mcpIssues, packages: packages)
            )
            return AgentRuntimeLaunchPreflightResult(
                status: .capabilityRuntimeResourcesMissing,
                phase: phase,
                reason: "mcp_server_executable_missing",
                detail: detail,
                auditFields: fields
            )
        }

        fields["diagnostic_result"] = AgentRuntimeLaunchPreflightResult.Status.capabilityRuntimeResourcesMissing.rawValue
        AppLogger.audit(.capabilityRuntimeIntegrity, category: "Worker", taskID: task.id, fields: fields, level: .error, fieldMaxLength: 240)
        finishPreLaunchFailure(
            task: task,
            run: run,
            modelContext: modelContext,
            reason: "capability_runtime_resources_missing",
            payload: CapabilityRuntimeIntegrityService.userMessage(for: issues),
            capabilityStop: .resources(issues, packages: packages, statuses: prerequisiteStatuses,
                connectors: resolutionSnapshot.fullInventory.connectors)
        )
        return AgentRuntimeLaunchPreflightResult(
            status: .capabilityRuntimeResourcesMissing,
            phase: phase,
            reason: "capability_runtime_resources_missing",
            detail: CapabilityRuntimeIntegrityService.userMessage(for: issues),
            auditFields: fields
        )
    }

    static func preflightCapabilitiesBeforeLaunchResultWithPrerequisiteChecks(
        task: AgentTask,
        run: TaskRun,
        modelContext: ModelContext,
        phase: RunPhase,
        contextText: String = "",
        preflightCache: PreflightCache = PreflightCache(),
        capabilityWorkingDirectory: String? = nil,
        capabilityResolutionSnapshot: TaskCapabilityResolutionSnapshot? = nil,
        precomputedRuntimeRequirements: TaskRuntimeRequirementSet? = nil,
        mcpDetectExecutable: (String) -> String = { RuntimePathResolver.detectExecutablePath(named: $0) },
        mcpIsExecutableFile: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) },
        runtimeProfile: (AgentRuntimeID) -> AgentRuntimeCapabilityProfile = {
            AgentRuntimeCapabilityProfileService.profile(for: $0, executablePath: "")
        }
    ) async -> AgentRuntimeLaunchPreflightResult {
        let resolutionSnapshot = capabilityResolutionSnapshot ?? TaskCapabilityResolutionSnapshot.capture(
            for: task,
            providerLaunchContextText: contextText
        )
        let prerequisiteStatuses = await prerequisiteStatusesBeforeLaunch(
            task: task,
            contextText: contextText,
            preflightCache: preflightCache,
            workingDirectory: capabilityWorkingDirectory
                ?? TaskWorkspaceAccess(task: task).codeWorkingDirectory,
            capabilityResolutionSnapshot: resolutionSnapshot
        )
        return preflightCapabilitiesBeforeLaunchResult(
            task: task,
            run: run,
            modelContext: modelContext,
            phase: phase,
            contextText: contextText,
            prerequisiteStatuses: prerequisiteStatuses,
            capabilityResolutionSnapshot: resolutionSnapshot,
            precomputedRuntimeRequirements: precomputedRuntimeRequirements,
            mcpDetectExecutable: mcpDetectExecutable,
            mcpIsExecutableFile: mcpIsExecutableFile,
            runtimeProfile: runtimeProfile
        )
    }

    private static func prerequisiteStatusesBeforeLaunch(
        task: AgentTask,
        contextText: String,
        preflightCache: PreflightCache,
        workingDirectory: String,
        capabilityResolutionSnapshot: TaskCapabilityResolutionSnapshot
    ) async -> [String: HealthStatus] {
        let packages = CapabilityRuntimeResourceMatcher.packageDefinitions(for: task.workspace)
        let enabledPackageIDs = Set(task.workspace?.enabledCapabilityIDs ?? [])
        let resolvedScope = capabilityResolutionSnapshot.scope(.providerLaunch(contextText: contextText))
        let selectedSkillNames = Set(
            resolvedScope.behaviorSkills.map(\.name)
                .map(CapabilityRuntimeResourceMatcher.normalizedName)
        )
        var statuses: [String: HealthStatus] = [:]

        for package in packages where shouldProbePrerequisites(
            package,
            enabledPackageIDs: enabledPackageIDs,
            selectedSkillNames: selectedSkillNames
        ) {
            let packageStatuses = await CapabilityHealthService.prerequisiteStatuses(
                for: package,
                cache: preflightCache,
                workingDirectory: workingDirectory
            )
            statuses.merge(packageStatuses) { _, new in new }
        }

        return statuses
    }

    private static func shouldProbePrerequisites(
        _ package: PluginPackage,
        enabledPackageIDs: Set<String>,
        selectedSkillNames: Set<String>
    ) -> Bool {
        if enabledPackageIDs.contains(package.id) {
            return true
        }
        let packageSkillNames = Set(
            package.skills.map { CapabilityRuntimeResourceMatcher.normalizedName($0.name) }
        )
        return !packageSkillNames.isDisjoint(with: selectedSkillNames)
    }

    static func preflightCapabilitiesBeforeLaunch(
        task: AgentTask,
        run: TaskRun,
        modelContext: ModelContext,
        phase: RunPhase,
        contextText: String = "",
        capabilityResolutionSnapshot: TaskCapabilityResolutionSnapshot? = nil,
        runtimeProfile: (AgentRuntimeID) -> AgentRuntimeCapabilityProfile = {
            AgentRuntimeCapabilityProfileService.profile(for: $0, executablePath: "")
        }
    ) -> Bool {
        preflightCapabilitiesBeforeLaunchResult(
            task: task,
            run: run,
            modelContext: modelContext,
            phase: phase,
            contextText: contextText,
            capabilityResolutionSnapshot: capabilityResolutionSnapshot,
            runtimeProfile: runtimeProfile
        ).didPass
    }

    private static func runtimeProfileProvider(
        _ configuration: AgentRuntimeConfiguration?
    ) -> (AgentRuntimeID) -> AgentRuntimeCapabilityProfile {
        guard let configuration else {
            return { runtime in
                AgentRuntimeCapabilityProfileService.profile(for: runtime, executablePath: "")
            }
        }
        return { runtime in
            let registeredRuntime = AgentRuntimeAdapterRegistry.registeredRuntime(
                rawValue: runtime.rawValue,
                fallback: configuration.defaultRuntimeID
            )
            let settings = AgentRuntimeAdapterRegistry.adapter(for: registeredRuntime)
                .launchSettings(configuration: configuration)
            return AgentRuntimeCapabilityProfileService.profile(
                for: registeredRuntime,
                executablePath: settings.executablePath
            )
        }
    }

    /// A run records the provider actually admitted for this launch. Prefer it
    /// over task metadata, which can contain a provider removed by a newer app.
    private static func registeredLaunchRuntime(task: AgentTask, run: TaskRun) -> AgentRuntimeID {
        let registeredTaskRuntime = AgentRuntimeAdapterRegistry.registeredRuntime(
            rawValue: task.runtimeID,
            fallback: TaskExecutionDefaults.runtime
        )
        return AgentRuntimeAdapterRegistry.registeredRuntime(
            rawValue: run.runtimeID,
            fallback: registeredTaskRuntime
        )
    }

    private static func runtimeReadinessFailureMessage(_ check: RuntimeReadinessCheck) -> String {
        let remediation = check.remediation.map { "\n\n\($0)" } ?? ""
        return """
        \(check.title) check failed before the agent ran:

        \(check.detail)\(remediation)
        """
    }

    private static func displayName(for connection: SSHConnection) -> String {
        let name = connection.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !name.isEmpty { return name }
        let alias = connection.configAlias.trimmingCharacters(in: .whitespacesAndNewlines)
        if !alias.isEmpty { return alias }
        return connection.host.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func dockerImagePreflightFailure(
        for readiness: DockerImageReadiness
    ) -> (
        reason: TaskRunStopReason,
        result: String,
        detail: String,
        remediation: String
    ) {
        switch readiness.state {
        case .ready:
            preconditionFailure("Ready Docker images do not produce a preflight failure")
        case .cliMissing:
            return (
                .dockerDaemonUnavailable,
                "docker_cli_missing",
                "Docker CLI was not found on this Mac.",
                "Install or reopen Docker Desktop, verify `docker version` works in Terminal, then retry."
            )
        case .listedButUnresolvable:
            return (
                .dockerImageUnavailable,
                "image_tag_unresolvable",
                readiness.detail,
                "Use Retry in the Environment box, or choose where the task runs there, then retry."
            )
        case .missing:
            return (
                .dockerImageUnavailable,
                "image_missing",
                readiness.detail,
                "Choose where the task runs in the Environment box, then retry."
            )
        case .invalidReference:
            return (
                .dockerImageUnavailable,
                "invalid_image_reference",
                readiness.detail,
                "Select or rebuild an image with a standard Docker image reference."
            )
        case .unsafeRemoteContext:
            return (
                .dockerContextUnapproved,
                "unsafe_remote_context",
                readiness.detail,
                "Switch Docker Desktop back to a local context, or add an explicit remote-Docker approval flow before using this context for ASTRA tasks."
            )
        case .daemonUnavailable:
            let cleaned = readiness.detail.trimmingCharacters(in: .whitespacesAndNewlines)
            return (
                .dockerDaemonUnavailable,
                "docker_unavailable",
                cleaned.isEmpty ? "Docker is not available." : cleaned,
                "Start Docker Desktop, verify `docker image inspect \(readiness.image)` works in Terminal, then retry."
            )
        }
    }

    private static func dockerImagePreflightFailureMessage(
        image: String,
        detail: String,
        remediation: String
    ) -> String {
        """
        Docker image preflight stopped this task before the agent ran:

        \(detail)

        Image: \(image)

        \(remediation)
        """
    }

    static func finishPreLaunchFailure(
        task: AgentTask,
        run: TaskRun,
        modelContext: ModelContext,
        reason: String,
        payload: String,
        launchBlock: TaskRunLaunchBlockPayload? = nil,
        capabilityStop: CapabilityStopPayload? = nil
    ) {
        run.status = .failed
        run.typedStopReason = TaskRunStopReason.custom(reason)
        run.completedAt = Date()
        TaskStateMachine.failFromRuntime(task, modelContext: modelContext, at: run.completedAt ?? Date())
        let event = TaskEvent(task: task, eventType: TaskEventTypes.System.error, payload: payload, run: run)
        modelContext.insert(event)
        if let launchBlock {
            modelContext.insert(TaskEvent.structuredPayloadEvent(
                task: task,
                eventType: TaskEventTypes.System.runtimeLaunchBlocked,
                payload: launchBlock,
                run: run
            ))
        }
        if let capabilityStop {
            modelContext.insert(TaskEvent.structuredPayloadEvent(
                task: task,
                eventType: TaskEventTypes.System.runtimeLaunchBlocked,
                payload: capabilityStop,
                run: run
            ))
        }
        AppLogger.audit(.taskFailed, category: "Worker", taskID: task.id, fields: [
            "reason": reason
        ], level: .error)
        WorkspacePersistenceCoordinator.saveAndAutoExport(workspace: task.workspace, modelContext: modelContext)
    }
}
