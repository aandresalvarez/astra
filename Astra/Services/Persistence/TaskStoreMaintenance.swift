import Foundation
import SwiftData
import ASTRAModels
import ASTRACore

/// One-time-per-launch housekeeping that keeps the task store aligned with the
/// board invariant ("only meaningful supervisable work"). It does three things,
/// all conservative and audited rather than silent:
///
///  1. Prune *abandoned* low-signal drafts — never-run greeting/probe chats that
///     have gone stale. This is what clears the long tail of "open chat, type
///     hi, wander off" drafts.
///  2. Remove *exact* duplicate Claude Code session imports — tasks that share a
///     workspace + provider `sessionId` because an import ran more than once.
///     Keeps the earliest copy.
///  3. Forget pasted composer attachments that macOS has purged from `$TMPDIR`
///     — the path can never resolve again, and leaving it wedges the task.
///
/// It never deletes work the user ran, pinned, planned, or recently touched.
public enum TaskStoreMaintenance {
    @discardableResult
    @MainActor
    public static func runStartupMaintenance(modelContext: ModelContext, now: Date = Date()) -> (prunedDrafts: Int, dedupedImports: Int, strippedPurgedInputs: Int) {
        let allTasks = (try? modelContext.fetch(FetchDescriptor<AgentTask>())) ?? []
        let pruned = pruneAbandonedDrafts(allTasks, modelContext: modelContext, now: now)
        let deduped = deduplicateImportedSessions(allTasks, modelContext: modelContext)
        let stripped = stripPurgedEphemeralInputs(allTasks, modelContext: modelContext)

        if pruned > 0 || deduped > 0 || stripped > 0 {
            try? modelContext.save()
        }
        // Always emit one line so the pass is observable in logs even on a
        // no-op launch (positive confirmation that maintenance ran). The
        // `hidden_drafts` is how many drafts the board still suppresses *after*
        // this pass — i.e. survivors that weren't stale enough to delete. The
        // pruned drafts are a subset of the hidden set (`allTasks` is the
        // pre-prune snapshot), so subtract them to keep the count accurate.
        let hidden = max(0, allTasks.filter(TaskHygiene.isHiddenFromBoard).count - pruned)
        AuditLoggingSeam.required.audit(.taskStats, category: "App", fields: [
            "operation": "task_store_maintenance",
            "scanned_tasks": String(allTasks.count),
            "pruned_abandoned_drafts": String(pruned),
            "deduped_session_imports": String(deduped),
            "stripped_purged_inputs": String(stripped),
            "hidden_drafts": String(hidden)
        ], level: .info)
        return (pruned, deduped, stripped)
    }

    /// Drop task inputs that pointed at a pasted or dropped composer
    /// attachment in `$TMPDIR` which macOS has since purged. The file can
    /// never come back (its name is random and the directory is system-owned),
    /// and while the path lingers the launch resolver has to explain it on
    /// every turn and the header file list shows a phantom entry. Existing
    /// temp files are left alone — `TaskInputMaterializer` moves those into
    /// the task folder on the next launch. Each affected task gets a durable
    /// `system.info` event naming what was dropped, so the thread itself
    /// explains a later run that lacks that context. Returns the number of
    /// entries removed across all tasks.
    @MainActor
    public static func stripPurgedEphemeralInputs(
        _ tasks: [AgentTask],
        modelContext: ModelContext,
        fileManager: FileManager = .default
    ) -> Int {
        var removed = 0
        for task in tasks where task.inputs.contains(where: { EphemeralComposerAttachment.isEphemeralPath($0) }) {
            // A launch that copied the paste into the task folder but exited
            // before saving the rewritten path leaves a durable copy behind;
            // point the input at that copy instead of forgetting it.
            let inputsFolder = (TaskWorkspaceAccess(task: task).taskFolder as NSString).appendingPathComponent("inputs")
            task.inputs = task.inputs.map { input in
                guard EphemeralComposerAttachment.isEphemeralPath(input) else { return input }
                let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !fileManager.fileExists(atPath: trimmed) else { return input }
                let durable = (inputsFolder as NSString).appendingPathComponent((trimmed as NSString).lastPathComponent)
                return fileManager.fileExists(atPath: durable) ? durable : input
            }
            let purged = task.inputs.filter { input in
                EphemeralComposerAttachment.isEphemeralPath(input)
                    && !fileManager.fileExists(atPath: input.trimmingCharacters(in: .whitespacesAndNewlines))
            }
            guard !purged.isEmpty else { continue }
            task.inputs.removeAll { purged.contains($0) }
            removed += purged.count
            let names = purged.map { ($0 as NSString).lastPathComponent }.joined(separator: ", ")
            modelContext.insert(TaskEvent(
                task: task,
                eventType: TaskEventTypes.System.info,
                payload: "ASTRA removed \(purged.count == 1 ? "a pasted attachment" : "\(purged.count) pasted attachments") that macOS had already cleaned out of the temporary folder: \(names). Later runs will not have that content unless it is pasted or attached again."
            ))
        }
        return removed
    }

    /// Delete low-signal drafts that have gone stale. Returns the count removed.
    @MainActor
    public static func pruneAbandonedDrafts(
        _ tasks: [AgentTask],
        modelContext: ModelContext,
        olderThan staleInterval: TimeInterval = 24 * 3600,
        now: Date = Date()
    ) -> Int {
        var removed = 0
        for task in tasks where TaskHygiene.isPrunableAbandonedDraft(task, olderThan: staleInterval, now: now) {
            guard (try? TaskTurnRequestOwnership.preserveLegacyBindings(taskID: task.id, in: modelContext)) != nil else { continue }
            // Kept, to be tried at a later launch, when its history cannot be read.
            guard TaskEventOwnership.delete(task, in: modelContext) else { continue }
            removed += 1
        }
        return removed
    }

    /// Collapse duplicate Claude Code session imports that share a workspace and
    /// `sessionId`, keeping the earliest-created copy. Returns the count removed.
    @MainActor
    public static func deduplicateImportedSessions(_ tasks: [AgentTask], modelContext: ModelContext) -> Int {
        // Group imported-session tasks by their (workspace, sessionId) identity.
        var groups: [String: [AgentTask]] = [:]
        for task in tasks where isImportedSessionTask(task) {
            guard let sessionId = task.sessionId, !sessionId.isEmpty else { continue }
            let workspaceKey = task.workspace?.id.uuidString ?? "no-workspace"
            groups[workspaceKey + "|" + sessionId, default: []].append(task)
        }

        var removed = 0
        for (_, duplicates) in groups where duplicates.count > 1 {
            // Keep one copy, delete the rest. Prefer a task with an active
            // durable turn request (its queued user message must survive —
            // startup dedup runs BEFORE turn recovery, and the scalar
            // `taskID` reference doesn't cascade, so deleting that task would
            // strand the request and lose the message), then a pinned task
            // (user-curated) so dedup never drops a pin in favour of an
            // unpinned twin, then the earliest import, then a stable id
            // tiebreaker — imported sessions overwrite createdAt with the
            // session start time, so ties are common and the survivor must
            // be deterministic.
            let sorted = duplicates.sorted { lhs, rhs in
                let lhsActive = hasActiveTurnRequests(lhs, modelContext: modelContext)
                let rhsActive = hasActiveTurnRequests(rhs, modelContext: modelContext)
                if lhsActive != rhsActive { return lhsActive }
                if lhs.isPinned != rhs.isPinned { return lhs.isPinned }
                if lhs.createdAt != rhs.createdAt { return lhs.createdAt < rhs.createdAt }
                return lhs.id.uuidString < rhs.id.uuidString
            }
            for task in sorted.dropFirst() {
                // Both copies carrying active requests is possible (a follow-up
                // was submitted from each before a restart); never delete a
                // task whose queued message would be lost with it.
                guard !hasActiveTurnRequests(task, modelContext: modelContext) else { continue }
                // Resolve its requests while the task is live, then delete the
                // task; when its history cannot be read it stays, and so do
                // its requests.
                let requests = ownedTurnRequests(for: task, modelContext: modelContext)
                guard TaskEventOwnership.delete(task, in: modelContext) else { continue }
                for request in requests { modelContext.delete(request) }
                removed += 1
            }
        }
        return removed
    }

    /// Whether the task has a durable turn request that is not yet terminal.
    /// Mirrors `TaskTurnRequestRepository.activeRequests` (app target, not
    /// importable here).
    @MainActor
    private static func hasActiveTurnRequests(_ task: AgentTask, modelContext: ModelContext) -> Bool {
        let taskID = task.id
        let completed = TaskTurnRequestState.completed.rawValue
        let failed = TaskTurnRequestState.failed.rawValue
        let cancelled = TaskTurnRequestState.cancelled.rawValue
        let descriptor = FetchDescriptor<TaskTurnRequest>(
            predicate: #Predicate {
                $0.taskID == taskID
                    && $0.stateRawValue != completed
                    && $0.stateRawValue != failed
                    && $0.stateRawValue != cancelled
            }
        )
        guard let requests = try? modelContext.fetch(descriptor),
              let candidates = try? TaskTurnRequestOwnership.candidates(taskID: taskID, in: modelContext) else { return true }
        return requests.contains { request in
            guard let owner = TaskTurnRequestOwnership.resolve(request, among: candidates) else { return true }
            return owner.persistentModelID == task.persistentModelID
        }
    }

    /// Turn requests reference their task by scalar id, so task deletion never
    /// cascades to them; remove the (terminal) rows with their task or they
    /// accumulate as permanent orphans. Ownership is resolved while the task
    /// is still live (the resolver leaves deleted tasks out); the caller
    /// deletes the rows only once the task's own deletion is accepted.
    @MainActor
    private static func ownedTurnRequests(for task: AgentTask, modelContext: ModelContext) -> [TaskTurnRequest] {
        let taskID = task.id
        let descriptor = FetchDescriptor<TaskTurnRequest>(
            predicate: #Predicate { $0.taskID == taskID }
        )
        guard let requests = try? modelContext.fetch(descriptor),
              let owned = try? TaskTurnRequestOwnership.owned(requests, by: task, in: modelContext),
              (try? TaskTurnRequestOwnership.preserveLegacyBindings(taskID: taskID, in: modelContext)) != nil else { return [] }
        return owned
    }

    /// A task created by `SessionScanner.importSessions`: a completed, archived
    /// run carrying a provider session id and the import marker event.
    private static func isImportedSessionTask(_ task: AgentTask) -> Bool {
        guard task.status == .completed, task.isDone else { return false }
        guard let sessionId = task.sessionId, !sessionId.isEmpty else { return false }
        return task.events.contains { event in
            event.payload.hasPrefix(SessionScanner.importedSessionMarker)
        }
    }
}
