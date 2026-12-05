import Foundation
import SwiftData
import ASTRACore
import ASTRAModels
import ASTRAPersistence

@MainActor
enum AgentRuntimeRunPersistence {
    private static func measureFinalizationPhase<T>(
        _ phase: String,
        task: AgentTask,
        run: TaskRun,
        traceID: String,
        _ work: () -> T
    ) -> T {
        let start = DispatchTime.now().uptimeNanoseconds
        let result = MainThreadPhase.tracking("run_finalize_\(phase)", work)
        PerformanceTelemetry.logIfNeeded(
            "run_finalize_phase",
            start: start,
            thresholdMilliseconds: PerformanceTelemetry.uiFrameThresholdMilliseconds,
            fields: finalizationPhaseFields(phase: phase, task: task, run: run, traceID: traceID)
        )
        return result
    }

    static func finalizationPhaseFields(
        phase: String,
        task: AgentTask,
        run: TaskRun,
        traceID: String
    ) -> [String: String] {
        [
            "phase": phase,
            "trace_id": traceID,
            "task_id": PerformanceTelemetryFields.abbreviatedID(task.id),
            "run_id": PerformanceTelemetryFields.abbreviatedID(run.id),
            "task_status": task.status.rawValue,
            "run_status": run.status.rawValue
        ]
    }

    static func finalizationParentFields(
        _ fields: [String: String],
        traceID: String
    ) -> [String: String] {
        fields.merging(["trace_id": traceID], uniquingKeysWith: { _, new in new })
    }

    // Use the same short, non-secret identity format as AuditTrace. Prefixing
    // a full UUID produced a 40+ character token that log redaction removed.
    static func traceID(for run: TaskRun) -> String { "run-finalize-" + run.id.uuidString.prefix(8).lowercased() }

    /// The task folder as one settlement sees it: scanned once, off the main
    /// actor, with the answers the context derive would otherwise ask the
    /// filesystem for under the actor. A settlement used to scan the folder
    /// five times, four of them on the main actor (twice recording the turn,
    /// once each for the handoff and the checkpoint).
    static func prepareOutputs(for task: AgentTask, run: TaskRun) async -> TaskOutputDiscovery.Preparation {
        let access = TaskWorkspaceAccess(task: task)
        let traceID = traceID(for: run)
        // Recording the turn moves a legacy `tasks/<id>` folder to its current
        // place. Moved here first, so the scan reads the folder where every
        // step after it will look for the files.
        WorkspaceFileLayout.migrateLegacyTaskFolderIfNeeded(
            workspacePath: access.effectiveWorkspacePath, taskID: task.id)
        let folder = access.taskFolder
        // The outputs recorded here are durable, so the scan below reads a
        // real walk of the folder, never the list kept from file events (a
        // failed or cancelled run has no verification before it). The scan
        // derives its file list off the actor itself. Detached: a Stop
        // cancels this task, and its outputs are recorded all the same.
        // The state stamp is taken before the walk: a state saved while the
        // folder is walked may describe a newer folder than the walk.
        let stateStamp = TaskContextStateManager.StateFileStamp(taskFolder: folder)
        let folderWalk = await Task.detached(priority: .utility) { await TaskFolderInventory.shared.freshWalk(of: folder) }.value
        #if DEBUG
        afterFolderWalkForTesting?(folder)
        #endif
        // The task (and its runs with it) may have been deleted while its folder was walked: read
        // nothing more from it, and hand back no files to record.
        guard !task.isDeleted, task.modelContext != nil, !run.isDeleted, run.modelContext != nil else { return .empty() }
        let candidatePaths = TaskOutputObservation.candidatePaths(for: task)
        var prepared = await TaskFolderInventory.whileReadingAsync(folderWalk) {
            await TaskOutputDiscovery.prepareAsync(
                in: folder, workspacePath: access.effectiveWorkspacePath, candidatePaths: candidatePaths)
        }
        #if DEBUG
        afterOutputScanForTesting?(folder)
        #endif
        // A state file saved while the folder was walked or scanned may come
        // from a newer view of the folder than this one. Deriving from the
        // older view would put it back, so the context is derived live
        // instead, as it was before there was an observation: an empty walk
        // walks the folder when it is read, so it is never older than the
        // state it records over, and never the list kept from file events.
        if stateStamp.isCurrent {
            prepared.freshWalk = folderWalk
        } else {
            prepared.observation = nil
            prepared.freshWalk = TaskFolderInventory.FreshWalk()
        }
        let resumedAt = DispatchTime.now().uptimeNanoseconds
        for (phase, milliseconds) in prepared.phaseMilliseconds(resumedAt: resumedAt) {
            PerformanceTelemetry.log("run_finalize_phase", durationMilliseconds: milliseconds,
                fields: finalizationPhaseFields(phase: phase, task: task, run: run, traceID: traceID))
        }
        return prepared
    }

    #if DEBUG
    /// Test seam for `prepareOutputs`, on the main actor after the scan
    /// returns and before its state stamp is checked. Handed the scanned
    /// folder, so a test can ignore other tests' settlements.
    static var afterOutputScanForTesting: ((String) -> Void)?
    /// The same, right after the folder walk the scan reads.
    static var afterFolderWalkForTesting: ((String) -> Void)?
    #endif

    @discardableResult
    static func recordSessionTurn(
        task: AgentTask,
        run: TaskRun,
        message: String,
        outputObservation: TaskOutputObservation? = nil
    ) -> Bool {
        let start = DispatchTime.now().uptimeNanoseconds
        defer {
            PerformanceTelemetry.logIfNeeded("run_finalize_phase", start: start,
                thresholdMilliseconds: PerformanceTelemetry.uiFrameThresholdMilliseconds,
                fields: finalizationPhaseFields(phase: "session_projection", task: task, run: run, traceID: traceID(for: run)))
        }
        let folder = (try? TaskWorkspaceAccess(task: task).ensureTaskFolder()) ?? ""
        guard !folder.isEmpty else { return false }

        let historySaved = SessionHistoryManager.recordTurn(
            taskFolder: folder,
            taskTitle: task.title,
            turnMessage: message,
            output: run.output,
            tokensUsed: run.tokensUsed,
            costUSD: run.costUSD,
            fileChanges: run.fileChanges,
            redactions: AgentSensitiveRedactions.values(for: task),
            durationMs: run.completedAt.map { Int($0.timeIntervalSince(run.startedAt) * 1000) },
            runID: run.id
        )
        let contextSaved = TaskContextStateManager.recordTurn(
            task: task, run: run, message: message, outputObservation: outputObservation)
        guard historySaved && contextSaved else { return false }

        // Tier 2 objective re-assessment: opt-in, background-only, and gated by
        // its own deterministic trigger predicate (turn/hash/staleness) so it
        // never runs on every turn even when the setting is on. Never awaited
        // here -- this must stay off the render/refresh path (INVARIANTS #2).
        if UserDefaults.standard.bool(forKey: AppStorageKeys.objectiveDriftDetectionEnabled) {
            // This independent, tool-free assessment is not task validation.
            // It must not inherit a settlement scope that will be sealed before
            // its asynchronous work finishes (or even starts).
            ObjectiveAssessmentService.schedule(task: task)
        } else {
            // Setting is off: drop any stale assessment left over from when it
            // was previously enabled so follow-up framing reverts to Tier-1-only
            // behavior immediately, per the Settings copy's "failures leave
            // existing behavior unchanged" contract. Synchronous and cheap (a
            // no-op when nothing is persisted); see
            // ObjectiveAssessmentService.clearAssessmentIfDriftDetectionDisabled.
            ObjectiveAssessmentService.clearAssessmentIfDriftDetectionDisabled(task: task)
        }
        return true
    }

    @discardableResult
    static func finalizeAndPersist(
        task: AgentTask,
        run: TaskRun,
        modelContext: ModelContext,
        phase: RunPhase,
        handoffDiscoveredFiles: [TaskOutputDiscoveredFile]? = nil,
        preparedOutputs: TaskOutputDiscovery.Preparation? = nil,
        autoExport: Bool = true,
        persist: (() -> Bool)? = nil
    ) async -> Bool {
        let start = DispatchTime.now().uptimeNanoseconds
        let traceID = traceID(for: run)
        // File discovery is independent of SwiftData. Prepare it asynchronously
        // before the ordered model commit so directory traversal does not
        // monopolize the main actor. No SwiftData model crosses actors.
        let discoveredFiles: [TaskOutputDiscoveredFile]
        // The handoff and the checkpoint below each refresh the task's
        // context. With the observation they answer from memory; without one
        // each scans the folder again under the actor.
        var outputObservation: TaskOutputObservation?
        // Their refreshes read the folder as the scan did, never the kept list.
        var scan: TaskOutputDiscovery.Preparation?
        if let handoffDiscoveredFiles {
            discoveredFiles = handoffDiscoveredFiles
        } else {
            let prepared: TaskOutputDiscovery.Preparation
            // A prepared scan holds absolute paths. If the task's folder is no
            // longer the one scanned, they name files that are not there.
            let currentFolder = TaskWorkspaceAccess(task: task).taskFolder
            if let preparedOutputs, preparedOutputs.taskFolder == nil || preparedOutputs.taskFolder == currentFolder {
                prepared = preparedOutputs
            } else {
                prepared = await prepareOutputs(for: task, run: run)
            }
            discoveredFiles = prepared.files
            outputObservation = prepared.observation
            scan = prepared
        }
        // Bound the inline output blob now that the run is finalized. Session
        // history already captured the full output via recordSessionTurn before
        // this call, so nothing the user can re-open is lost. Assign only when it
        // actually changes to avoid a needless SwiftData write.
        measureFinalizationPhase("output_cap", task: task, run: run, traceID: traceID) {
            let cappedOutput = TaskRunOutputCap.capped(run.output)
            if cappedOutput != run.output {
                run.setOutput(cappedOutput)
            }
        }

        let artifactReconciliation = measureFinalizationPhase("artifact_reconciliation", task: task, run: run, traceID: traceID) {
            TaskArtifactPersistenceService.reconcileTaskOutputArtifacts(
                discoveredFiles, for: task, registering: .writtenBy(run, workspacePath: nil), modelContext: modelContext)
        }
        measureFinalizationPhase("event_compaction", task: task, run: run, traceID: traceID) {
            AgentEventCompactor.compactEvents(for: task, modelContext: modelContext)
        }
        measureFinalizationPhase("policy_manifest", task: task, run: run, traceID: traceID) {
            AgentPolicyManifestService.recordPostRunSummary(task: task, run: run, modelContext: modelContext)
        }
        func readingScan<T>(_ body: () -> T) -> T { scan?.reading(body) ?? body() }
        _ = measureFinalizationPhase("worker_handoff", task: task, run: run, traceID: traceID) {
            readingScan {
                TaskWorkerHandoffService.recordCreatedIfNeeded(
                    task: task,
                    run: run,
                    modelContext: modelContext,
                    discoveredFiles: discoveredFiles,
                    outputObservation: outputObservation
                )
            }
        }
        _ = measureFinalizationPhase("mission_checkpoint", task: task, run: run, traceID: traceID) {
            readingScan {
                MissionHardeningService.recordCheckpoint(task: task, run: run, modelContext: modelContext,
                    outputObservation: outputObservation)
            }
        }

        let finishedAt = Date()
        task.updatedAt = finishedAt
        if task.isTerminal {
            task.completedAt = finishedAt
        }
        task.markUnreadForCurrentStatus(at: finishedAt)

        let auditFields = measureFinalizationPhase("audit_fields", task: task, run: run, traceID: traceID) {
            fields(task: task, run: run, phase: phase,
                persistedArtifactCount: artifactReconciliation.createdArtifacts.count)
        }
        let saved = measureFinalizationPhase("save_and_auto_export", task: task, run: run, traceID: traceID) {
            if let persist { return persist() }
            if !autoExport {
                return WorkspacePersistenceCoordinator.saveWithoutAutoExport(modelContext: modelContext,
                    taskID: task.id, auditFields: auditFields)
            }
            return WorkspacePersistenceCoordinator.saveAndAutoExport(
                workspace: task.workspace,
                modelContext: modelContext,
                taskID: task.id,
                auditFields: auditFields
            )
        }

        var telemetryFields = auditFields
        telemetryFields["task_id"] = PerformanceTelemetryFields.abbreviatedID(task.id)
        telemetryFields["run_id"] = PerformanceTelemetryFields.abbreviatedID(run.id)
        telemetryFields = finalizationParentFields(telemetryFields, traceID: traceID)
        PerformanceTelemetry.logIfNeeded(
            "run_finalize_persist",
            start: start,
            thresholdMilliseconds: PerformanceTelemetry.backgroundThresholdMilliseconds,
            fields: telemetryFields
        )
        return saved
    }

    static func fields(
        task: AgentTask,
        run: TaskRun,
        phase: RunPhase,
        persistedArtifactCount: Int = 0
    ) -> [String: String] {
        let start = DispatchTime.now().uptimeNanoseconds
        // Count the relationship without reading every historical event's properties.
        // Only the current run needs typed counts on the finalization path.
        let eventCount = task.events.count
        var runEventCount = 0
        var responseEventCount = 0
        var thinkingEventCount = 0
        var toolUseEventCount = 0
        var toolResultEventCount = 0
        var errorEventCount = 0
        for event in TaskHistoryRead.events(for: task, runID: run.id) {
            runEventCount += 1
            switch event.type {
            case "agent.response": responseEventCount += 1
            case "agent.thinking": thinkingEventCount += 1
            case "tool.use": toolUseEventCount += 1
            case "tool.result": toolResultEventCount += 1
            case "error": errorEventCount += 1
            default: break
            }
        }
        let artifactCount = task.artifacts.count
        var fields: [String: String] = [
            "phase": phase.rawValue,
            "runtime": run.runtimeID ?? task.resolvedRuntimeID.rawValue,
            "task_status": task.status.rawValue,
            "run_status": run.status.rawValue,
            "run_stop_reason": run.stopReason,
            "exit_code": run.exitCode.map(String.init) ?? "none",
            "provider_version": run.providerVersion ?? "unknown"
        ]
        fields["run_output_chars"] = String(run.output.count)
        fields["run_output_bucket"] = PerformanceTelemetryFields.byteBucket(run.output.utf8.count)
        fields["event_count"] = String(eventCount)
        fields["response_event_count"] = String(responseEventCount)
        fields["thinking_event_count"] = String(thinkingEventCount)
        fields["tool_use_event_count"] = String(toolUseEventCount)
        fields["tool_result_event_count"] = String(toolResultEventCount)
        fields["error_event_count"] = String(errorEventCount)
        fields["run_event_count"] = String(runEventCount)
        fields["file_changes"] = String(run.fileChanges.count)
        fields["artifact_count"] = String(artifactCount)
        fields["task_artifacts"] = String(artifactCount)
        fields["persisted_task_output_artifacts"] = String(persistedArtifactCount)
        fields["tokens_input"] = String(run.inputTokens)
        fields["tokens_output"] = String(run.outputTokens)
        PerformanceTelemetry.logIfNeeded(
            "run_persistence_fields",
            start: start,
            thresholdMilliseconds: PerformanceTelemetry.uiFrameThresholdMilliseconds,
            fields: [
                "task_id": PerformanceTelemetryFields.abbreviatedID(task.id),
                "run_id": PerformanceTelemetryFields.abbreviatedID(run.id),
                "event_count": PerformanceTelemetryFields.count(eventCount),
                "run_event_count": PerformanceTelemetryFields.count(runEventCount),
                "artifact_count": PerformanceTelemetryFields.count(artifactCount)
            ]
        )
        return fields
    }
}
