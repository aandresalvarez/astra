import Foundation
import SwiftData
import ASTRAModels
import ASTRACore

@MainActor
public enum WorkspacePersistenceCoordinator {
    /// Keeps a validated caller's cached retention metadata current without
    /// publishing a mirror or committing unrelated editor work.
    public static func refreshPluginCredentialEvidence(_ records: [RetiredPluginActivation],
        workspace: Workspace, modelContext: ModelContext) throws {
        try PluginCredentialEvidenceUpgrade.refresh(records, workspace: workspace, context: modelContext)
    }

    /// The workspace is retained through debounce, projection and write so a
    /// termination flush can drain the current mirror synchronously.
    private struct PendingExport {
        let id: UUID
        let workspace: Workspace
        // The caller owns persistence. A deferred mirror must not keep a closed
        // context (and its autosave timer) alive. Active reads retain their
        // container only while actually reading; termination drains live owners.
        weak var context: ModelContext?
        let source: WorkspaceSavedExportSource
        let lease: WorkspaceSavedExportLease?
        // A committed save is still owed when setup cannot launch a job.
        var task: Task<Void, Never>?
        // A paced request has no lease while it waits. This read ticket,
        // taken after its save, lets a later explicit write retire it, and
        // its epoch tells the request that a retire happened meanwhile.
        var waitingRead: WorkspaceAutoExportGate.ReadTicket? = nil
    }

    // Committed projections and unsaved debounce work are distinct obligations.
    // A debounce can replace another debounce; only a successful replacement
    // save/export can supersede a committed projection.
    private static var savedExports: [UUID: PendingExport] = [:]
    private static var debouncedExports: [UUID: PendingExport] = [:]

    @discardableResult
    public static func saveAndAutoExport(
        workspace: Workspace?,
        modelContext: ModelContext,
        taskID: UUID? = nil,
        auditFields: [String: String] = [:]
    ) -> Bool {
        var didSave = false
        do {
            try WorkspacePersistenceWork.measure("swiftdata_save", workspaceID: workspace?.id.uuidString ?? "none") {
                try WorkspaceSavedExportLease.preservingPriorProjection(
                    for: shouldSkipAutoExport() ? nil : workspace?.id, context: modelContext) {
                    try modelContext.save()
                }
            }
            didSave = true
            if taskID != nil || !auditFields.isEmpty {
                var fields = auditFields
                fields["result"] = "swiftdata_save_succeeded"
                fields["workspace_id"] = workspace?.id.uuidString ?? "none"
                AuditLoggingSeam.required.audit(.runtimePersistenceSummary, category: "Persistence", taskID: taskID, fields: fields, level: .debug)
            }
        } catch {
            var fields = auditFields
            fields["result"] = "swiftdata_save_failed"
            fields["workspace_id"] = workspace?.id.uuidString ?? "none"
            fields["error_type"] = String(describing: type(of: error))
            AuditLoggingSeam.required.audit(.runtimePersistenceSummary, category: "Persistence", taskID: taskID, fields: fields, level: .error)
            AuditLoggingSeam.required.audit(.workspaceExported, category: "Persistence", fields: [
                "result": "swiftdata_save_failed",
                "error_type": String(describing: type(of: error))
            ], level: .error)
        }

        guard didSave else { return didSave }
        guard let workspace else { return didSave }
        debouncedExports.removeValue(forKey: workspace.id)?.task?.cancel()
        guard !shouldSkipAutoExport() else {
            AuditLoggingSeam.required.audit(.workspaceExported, category: "Persistence", fields: [
                "result": "skipped",
                "reason": "launch_flag"
            ], level: .debug)
            return didSave
        }
        enqueueSavedAutoExport(workspace: workspace, modelContext: modelContext)
        return didSave
    }

    /// Persists the SwiftData context without exporting the workspace JSON
    /// mirror, returning whether the save succeeded (mirrors `saveAndAutoExport`'s
    /// non-throwing style, not `saveWithoutAutoExportOrThrow` — this has no
    /// `workspace` parameter since it never exports, and records `auto_export`
    /// as "skipped" rather than "deferred"). For bookkeeping saves whose state
    /// is guaranteed to be superseded by a later, more authoritative
    /// save-and-export call (e.g. pre-admission lock events), so the mirror
    /// is never snapshotted mid-transition.
    ///
    /// `auditsSuccess: false` keeps `taskID`/`auditFields` attributing the
    /// *failure* while paying nothing on the success path. Every other caller
    /// here is a once-per-lifecycle event, but the transcript's pre-read flush
    /// runs once per invalidation while a task streams: `AppLogger.emit` is not
    /// level-gated, so even a `.debug` audit sanitizes fields, writes os_log,
    /// posts a notification and queues two file appends on the calling thread.
    @discardableResult
    public static func saveWithoutAutoExport(
        modelContext: ModelContext,
        taskID: UUID? = nil,
        auditFields: [String: String] = [:],
        auditsSuccess: Bool = true
    ) -> Bool {
        do {
            // The transcript's frequent pre-read flush deliberately emits no
            // success audit when auditsSuccess is false. Keep it free of
            // timing audits too; save-and-export boundaries are measured above.
            try modelContext.save()
            if auditsSuccess, taskID != nil || !auditFields.isEmpty {
                var fields = auditFields
                fields["result"] = "swiftdata_save_succeeded"
                fields["auto_export"] = "skipped"
                AuditLoggingSeam.required.audit(.runtimePersistenceSummary, category: "Persistence", taskID: taskID, fields: fields, level: .debug)
            }
            return true
        } catch {
            var fields = auditFields
            fields["result"] = "swiftdata_save_failed"
            fields["auto_export"] = "skipped"
            fields["error_type"] = String(describing: type(of: error))
            AuditLoggingSeam.required.audit(.runtimePersistenceSummary, category: "Persistence", taskID: taskID, fields: fields, level: .error)
            return false
        }
    }

    public static func saveAndAutoExportOrThrow(
        workspace: Workspace?,
        modelContext: ModelContext,
        taskID: UUID? = nil,
        auditFields: [String: String] = [:]
    ) throws {
        do {
            try WorkspacePersistenceWork.measure("swiftdata_save", workspaceID: workspace?.id.uuidString ?? "none") {
                try WorkspaceSavedExportLease.preservingPriorProjection(
                    for: shouldSkipAutoExport() ? nil : workspace?.id, context: modelContext) {
                    try modelContext.save()
                }
            }
            if taskID != nil || !auditFields.isEmpty {
                var fields = auditFields
                fields["result"] = "swiftdata_save_succeeded"
                fields["workspace_id"] = workspace?.id.uuidString ?? "none"
                AuditLoggingSeam.required.audit(.runtimePersistenceSummary, category: "Persistence", taskID: taskID, fields: fields, level: .debug)
            }
        } catch {
            var fields = auditFields
            fields["result"] = "swiftdata_save_failed"
            fields["workspace_id"] = workspace?.id.uuidString ?? "none"
            fields["error_type"] = String(describing: type(of: error))
            AuditLoggingSeam.required.audit(.runtimePersistenceSummary, category: "Persistence", taskID: taskID, fields: fields, level: .error)
            AuditLoggingSeam.required.audit(.workspaceExported, category: "Persistence", fields: [
                "result": "swiftdata_save_failed",
                "error_type": String(describing: type(of: error))
            ], level: .error)
            throw error
        }

        guard let workspace else { return }
        debouncedExports.removeValue(forKey: workspace.id)?.task?.cancel()
        guard !shouldSkipAutoExport() else {
            AuditLoggingSeam.required.audit(.workspaceExported, category: "Persistence", fields: [
                "result": "skipped",
                "reason": "launch_flag"
            ], level: .debug)
            return
        }
        enqueueSavedAutoExport(workspace: workspace, modelContext: modelContext)
    }

    // May also save a private worker-owned context on that worker's executor.
    nonisolated public static func saveWithoutAutoExportOrThrow(
        workspace: Workspace?,
        modelContext: ModelContext,
        taskID: UUID? = nil,
        auditFields: [String: String] = [:]
    ) throws {
        do {
            try WorkspacePersistenceWork.measure("swiftdata_save", workspaceID: workspace?.id.uuidString ?? "none") {
                try modelContext.save()
            }
            if taskID != nil || !auditFields.isEmpty {
                var fields = auditFields
                fields["result"] = "swiftdata_save_succeeded"
                fields["workspace_id"] = workspace?.id.uuidString ?? "none"
                fields["auto_export"] = "deferred"
                AuditLoggingSeam.required.audit(.runtimePersistenceSummary, category: "Persistence", taskID: taskID, fields: fields, level: .debug)
            }
        } catch {
            var fields = auditFields
            fields["result"] = "swiftdata_save_failed"
            fields["workspace_id"] = workspace?.id.uuidString ?? "none"
            fields["auto_export"] = "deferred"
            fields["error_type"] = String(describing: type(of: error))
            AuditLoggingSeam.required.audit(.runtimePersistenceSummary, category: "Persistence", taskID: taskID, fields: fields, level: .error)
            AuditLoggingSeam.required.audit(.workspaceExported, category: "Persistence", fields: [
                "result": "swiftdata_save_failed",
                "error_type": String(describing: type(of: error))
            ], level: .error)
            throw error
        }
    }

    /// Called only after a successful save. The mirror reads that durable
    /// authority on its own actor rather than faulting every task's history on
    /// the main actor at each settlement checkpoint. Keep the request pending
    /// through the write so termination can synchronously drain it.
    ///
    /// A paced request (the default) waits for its store's capture batch
    /// (`WorkspaceMirrorCapturePacing`): one store copy per interval serves
    /// every workspace saved meanwhile. A save made during the wait replaces
    /// this request and joins the same copy. Explicit callers pass
    /// `paced: false`, and the termination drain never waits.
    @discardableResult
    static func enqueueSavedAutoExport(workspace: Workspace, modelContext: ModelContext,
                                      writer: WorkspaceAutoExportWriter = .shared,
                                      reader: WorkspaceSavedAutoExport = .shared,
                                      paced: Bool = true,
                                      completion: (@MainActor (Bool) -> Void)? = nil) -> Task<Void, Never>? {
        let workspaceID = workspace.id
        let container = modelContext.container
        let source = WorkspaceSavedExportSource(container)
        let requestID = UUID()
        // Unprepared reads may coalesce. A prepared value remains publishable
        // until its replacement has actually prepared and promoted a ticket.
        if savedExports[workspaceID]?.lease?.isSealed != true { savedExports[workspaceID]?.task?.cancel() }
        // Record the newer obligation before destination or registry setup.
        // Even a successful older fallback cannot complete this newer save.
        savedExports[workspaceID] = PendingExport(
            id: requestID, workspace: workspace, context: modelContext, source: source, lease: nil,
            task: nil
        )
        let target = WorkspaceConfigManager.autoExportTarget(for: workspace.primaryPath)
        guard let url = target.url else {
            logSkippedExport(workspace: workspace, reason: target.reason)
            completion?(false)
            return nil
        }
        // Register before dispatch, ordered with deletion on the saving actor.
        guard registerMirror(path: workspace.primaryPath, workspaceID: workspaceID, modelContext: modelContext) else {
            completion?(false)
            return nil
        }
        if paced, let joined = WorkspaceMirrorCapturePacing.join(container: container, reader: reader) {
            let batch = joined.batch, member = joined.member
            // Admit credential evidence now, while the saving context is
            // clean: an edit made during the wait would make admission refuse.
            guard admitCredentialEvidence(workspace: workspace, modelContext: modelContext) else {
                batch.leave(member)
                completion?(false)
                return nil
            }
            let waitingRead = WorkspaceAutoExportGate.shared.beginRead(for: workspaceID.uuidString)
            savedExports[workspaceID]?.waitingRead = waitingRead
            // The task holds neither the context nor the container: the
            // pending entry keeps only a weak context, as for an immediate request.
            savedExports[workspaceID]?.task = Task { @MainActor in
                var written = false
                defer {
                    batch.leave(member)
                    completion?(written)
                }
                do {
                    // Before the batch closes, wait for the store's previous
                    // copy to finish and a full interval after it.
                    var wake = batch.deadline
                    while true {
                        try await Task.sleep(until: wake, clock: .continuous)
                        guard let later = await batch.earliestStart(), later > .now else { break }
                        wake = later
                    }
                } catch { return }
                batch.close()
                guard !Task.isCancelled, let pending = savedExports[workspaceID], pending.id == requestID else { return }
                // A store removed or replaced during the wait is not read,
                // even if its old context is still alive.
                guard let context = pending.context,
                      source.resolve(workspaceID: workspaceID.uuidString) != nil,
                      !workspace.isDeleted, workspace.modelContext != nil else {
                    savedExports[workspaceID] = nil
                    return
                }
                // Read under the ticket taken at enqueue, so publication
                // order is the save's: an explicit snapshot reserved during
                // the wait still lands after (and over) this mirror, and if
                // it fails this mirror still lands. A retire (an explicit
                // mirror, a deletion) during the wait ends the ticket; the
                // obligation then stays pending for the next save or the drain.
                guard WorkspaceAutoExportGate.shared.isCurrent(waitingRead) else { return }
                let reserved = reserveSavedRead(workspace: workspace, modelContext: context,
                    requestID: requestID, source: source, ticket: waitingRead)
                await batch.reservedRead(member)
                written = await publishSavedRead(lease: reserved.lease, source: source, workspace: workspace,
                    workspaceID: workspaceID, requestID: requestID, url: url, writer: writer, reader: reader,
                    batch: .init(id: batch.id, readReservedAt: reserved.reservedAt))
            }
            return savedExports[workspaceID]?.task
        }
        guard admitCredentialEvidence(workspace: workspace, modelContext: modelContext) else {
            completion?(false)
            return nil
        }
        let lease = reserveSavedRead(workspace: workspace, modelContext: modelContext,
            requestID: requestID, source: source).lease
        savedExports[workspaceID]?.task = Task { @MainActor in
            var written = false
            defer { completion?(written) }
            guard !Task.isCancelled else { return }
            written = await publishSavedRead(lease: lease, source: source, workspace: workspace,
                workspaceID: workspaceID, requestID: requestID, url: url, writer: writer, reader: reader, batch: nil)
        }
        return savedExports[workspaceID]?.task
    }

    /// Admission may save new evidence, so it runs before the read is
    /// reserved: that save cannot invalidate the projection being dispatched.
    private static func admitCredentialEvidence(workspace: Workspace, modelContext: ModelContext) -> Bool {
        do {
            try PluginCredentialEvidenceUpgrade.admit(workspace: workspace, context: modelContext)
            return true
        } catch {
            logSkippedExport(workspace: workspace, reason: "credential_evidence_admission_failed")
            return false
        }
    }

    private static func reserveSavedRead(workspace: Workspace, modelContext: ModelContext, requestID: UUID,
                                         source: WorkspaceSavedExportSource,
                                         ticket waitingTicket: WorkspaceAutoExportGate.ReadTicket? = nil)
                                         -> (lease: WorkspaceSavedExportLease, reservedAt: UInt64) {
        let ticket = waitingTicket ?? WorkspaceAutoExportGate.shared.beginRead(for: workspace.id.uuidString)
        let reservedAt = DispatchTime.now().uptimeNanoseconds
        let lease = WorkspaceSavedExportLease(context: modelContext, workspace: workspace, ticket: ticket)
        savedExports[workspace.id] = PendingExport(id: requestID, workspace: workspace,
            context: modelContext, source: source, lease: lease, task: savedExports[workspace.id]?.task)
        return (lease, reservedAt)
    }

    /// Takes the ID by value: the workspace model may be unusable once its
    /// owner closes, so it is read only after the context checks below.
    private static func publishSavedRead(lease: WorkspaceSavedExportLease, source: WorkspaceSavedExportSource,
                                         workspace: Workspace, workspaceID: UUID, requestID: UUID, url: URL,
                                         writer: WorkspaceAutoExportWriter, reader: WorkspaceSavedAutoExport,
                                         batch: WorkspaceSavedAutoExport.BatchRead?) async -> Bool {
        var written = false
        if let prepared = await reader.prepareForExport(source: source,
            workspaceID: workspaceID, url: url, lease: lease, batch: batch),
           !Task.isCancelled, let publication = lease.promote() {
            written = await writer.write(prepared.config, to: url,
                workspaceID: workspaceID.uuidString, ticket: publication)
        }
        // An old completion must never erase a newer pending request.
        if savedExports[workspaceID]?.id == requestID,
           written || savedExports[workspaceID]?.context == nil || source.resolve() == nil ||
            workspace.isDeleted || workspace.modelContext == nil {
            savedExports[workspaceID] = nil
        }
        return withExtendedLifetime(lease) { written }
    }

    /// Writes only durable state using the background projection reader. The
    /// acknowledgement belongs to this actual write, never to an empty queue
    /// or a completed task (both can also mean cancellation or failed setup).
    public static func exportSavedMirrorNow(workspace: Workspace, modelContext: ModelContext) async -> Bool {
        guard !Task.isCancelled, !modelContext.hasChanges else { return false }
        if shouldSkipAutoExport() { return true }
        if workspace.primaryPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return true }
        let written = await withCheckedContinuation { continuation in
            enqueueSavedAutoExport(workspace: workspace, modelContext: modelContext, paced: false,
                completion: { continuation.resume(returning: $0) })
        }
        return written && !Task.isCancelled
    }

    /// Enqueues the committed state after a worker-owned context saved. The UI
    /// context is only the lifetime/destination owner; its unsaved edits are not
    /// committed or projected. Keep the existing pending-export/quit drain path.
    public static func scheduleSavedMirrorExport(workspace: Workspace?, modelContext: ModelContext) {
        guard let workspace, !workspace.isDeleted, !shouldSkipAutoExport() else { return }
        // A UI edit may still owe a debounce save; do not discard it.
        enqueueSavedAutoExport(workspace: workspace, modelContext: modelContext)
    }

    private static func registerMirror(path: String, workspaceID: UUID, modelContext: ModelContext) -> Bool {
        guard WorkspaceMirrorRegistry(for: modelContext)?.register([path]) ?? true else {
            AuditLoggingSeam.required.audit(.workspaceExported, category: "Persistence", fields: [
                "result": "auto_export_skipped", "reason": "mirror_registry_unwritable",
                "workspace_id": workspaceID.uuidString
            ], level: .debug)
            return false
        }
        return true
    }

    private static func logSkippedExport(workspace: Workspace, reason: String) {
        AuditLoggingSeam.required.audit(.workspaceExported, category: "Persistence", fields: [
            "result": "auto_export_skipped", "reason": reason, "workspace_id": workspace.id.uuidString
        ], level: .debug)
    }

    /// A successful explicit snapshot can finish the work owed by an older
    /// coordinator request. Failed writes and later/debounced saves stay owed.
    static func autoExportDidWrite(_ ticket: WorkspaceAutoExportGate.Ticket) {
        guard let id = UUID(uuidString: ticket.workspaceID),
              let pending = savedExports[id],
              let owed = pending.lease?.readTicket.revision ?? pending.waitingRead?.revision,
              WorkspaceAutoExportGate.shared.isCurrent(ticket) else { return }
        guard ticket.coveredReadRevision >= owed else { return }
        pending.task?.cancel()
        savedExports[id] = nil
    }

    /// A synchronous mirror written from the live context covers every save
    /// made before it, and the retire before it already ended any pending
    /// read. Settle the request (waiting or reading) instead of leaving it
    /// owed, which would copy the store again at its deadline or at quit.
    static func settleWaitingSavedExport(workspace: Workspace, modelContext: ModelContext) {
        let workspaceID = workspace.id
        guard let pending = savedExports[workspaceID] else { return }
        guard explicitSourceCovers(pending, workspace: workspace, modelContext: modelContext) else {
            rearmPendingSavedExport(workspaceID: workspaceID)
            return
        }
        pending.task?.cancel()
        savedExports[workspaceID] = nil
    }

    /// The retire before a failed synchronous mirror also ended the pending
    /// request's read. Queue it again so the saved state still reaches the
    /// mirror without waiting for another save or the quit drain.
    /// Another context may hold a stale copy of this workspace. Unless it has
    /// unsaved edits affecting this workspace (its rows or children), its
    /// write can be no newer than the saved store, so the pending request
    /// must reread the store. Such edits are a newer explicit intent, which
    /// the retire protects. Unrelated edits in that context prove nothing.
    private static func explicitSourceCovers(_ pending: PendingExport, workspace: Workspace,
                                             modelContext: ModelContext) -> Bool {
        pending.context === modelContext
            || WorkspaceExportChangeScope.capture(modelContext).affects(workspace, id: workspace.id)
    }

    /// Called once an explicit asynchronous export has reserved its ticket.
    /// A snapshot from a context that does not cover the pending save would
    /// otherwise settle it by revision alone; re-arming takes a newer read,
    /// so that snapshot can neither settle nor outlast the saved state.
    static func explicitExportReserved(workspace: Workspace, modelContext: ModelContext) {
        guard let pending = savedExports[workspace.id],
              !explicitSourceCovers(pending, workspace: workspace, modelContext: modelContext) else { return }
        rearmPendingSavedExport(workspaceID: workspace.id)
    }

    /// Re-queues with the request's own saving context and workspace.
    static func rearmPendingSavedExport(workspaceID: UUID) {
        guard let pending = savedExports[workspaceID], let context = pending.context,
              !pending.workspace.isDeleted, !shouldSkipAutoExport() else { return }
        enqueueSavedAutoExport(workspace: pending.workspace, modelContext: context)
    }

    public static func scheduleAutoExport(
        workspace: Workspace?,
        modelContext: ModelContext,
        delayNanoseconds: UInt64 = 600_000_000
    ) {
        guard let workspace else {
            saveAndAutoExport(workspace: nil, modelContext: modelContext)
            return
        }
        let workspaceID = workspace.id
        let container = modelContext.container
        let source = WorkspaceSavedExportSource(container)
        let requestID = UUID()
        debouncedExports[workspaceID]?.task?.cancel()
        debouncedExports[workspaceID] = PendingExport(
            id: requestID, workspace: workspace, context: modelContext,
            source: source, lease: nil,
            task: Task { @MainActor in
                defer { withExtendedLifetime(container) {} }
                do { try await Task.sleep(nanoseconds: delayNanoseconds) }
                catch { return }
                guard !Task.isCancelled, debouncedExports[workspaceID]?.id == requestID else { return }
                // A delayed save still belongs to its original store, even
                // if another store now exists at that URL. Check before
                // touching the old context or faulting its workspace models.
                guard source.resolve(workspaceID: workspaceID.uuidString) != nil else {
                    debouncedExports[workspaceID] = nil
                    return
                }
                // Success retires this debounce and enqueues its committed
                // replacement. Failure keeps both obligations drainable.
                saveAndAutoExport(workspace: workspace, modelContext: modelContext)
            }
        )
    }

    public static func flushPendingExport(workspace: Workspace?, modelContext: ModelContext) {
        // Do not cancel the committed projection (or its debounce) before the
        // replacement actually saves. A read-only/failed save owes the old one.
        saveAndAutoExport(workspace: workspace, modelContext: modelContext)
    }

    /// Count workspaces, even if both committed and unsaved work is pending.
    public static var pendingExportWorkspaceCount: Int {
        pendingExportWorkspaceIDs.count
    }

    static var pendingExportWorkspaceIDs: Set<UUID> { Set(savedExports.keys).union(debouncedExports.keys) }

    /// Wait for the committed projection first, without saving pending edits.
    /// With only a debounce queued, wait for that scheduled attempt instead.
    /// A failure or invalidation may still leave an obligation to drain.
    static func waitForPendingExport(workspaceID: UUID) async {
        if let saved = savedExports[workspaceID] { await saved.task?.value }
        else { await debouncedExports[workspaceID]?.task?.value }
    }

    /// Writes every pending mirror, including projections already off-main.
    ///
    /// `scheduleAutoExport` puts the `.astra-workspace.json` mirror 600 ms
    /// behind its SwiftData save, so quitting inside that window drops the
    /// pending write and leaves the mirror stale (a task the user just read
    /// keeps its `unreadAt`, and a later import or recovery resurrects it as
    /// unread). Termination drains the queue through here.
    ///
    /// Bounded on purpose: only workspaces with a still-pending export are
    /// written, and the debounce coalesces to at most one entry per workspace,
    /// so this cannot fan out across the whole workspace list on quit.
    /// Returns how many mirrors were written.
    ///
    /// The write is synchronous rather than going through `saveAndAutoExport`.
    /// That path hands the encode and file write to a detached task, which is
    /// not guaranteed to be scheduled before the process exits, so at quit time
    /// it would drop exactly the write this call exists to make.
    /// `WorkspaceRecoveryService` uses the same synchronous
    /// `autoExportTarget` + `exportToFileResult` shape for the same reason.
    @discardableResult
    public static func flushAllPendingExports(modelContext: ModelContext) -> Int {
        drainPendingExports(modelContext: modelContext, workspaceIDs: nil)
    }

    /// Runs the same synchronous drain for one owner, preserving unrelated
    /// committed exports and debounces.
    @discardableResult
    static func flushPendingExportSynchronously(workspaceID: UUID, modelContext: ModelContext) -> Int {
        drainPendingExports(modelContext: modelContext, workspaceIDs: [workspaceID])
    }

    @discardableResult
    static func flushPendingExportsSynchronously(workspaceIDs: Set<UUID>, modelContext: ModelContext) -> Int {
        drainPendingExports(modelContext: modelContext, workspaceIDs: workspaceIDs)
    }

    private static func drainPendingExports(modelContext: ModelContext, workspaceIDs: Set<UUID>?) -> Int {
        let saved = savedExports.filter { workspaceIDs?.contains($0.key) ?? true }
        let debounced = debouncedExports.filter { workspaceIDs?.contains($0.key) ?? true }
        var pending = saved
        for (id, entry) in debounced {
            if entry.context != nil, entry.source.resolve() != nil { pending[id] = entry }
            else if pending[id] == nil { pending[id] = entry }
        }
        for entry in saved.values { entry.task?.cancel() }
        for entry in debounced.values { entry.task?.cancel() }
        for id in Set(saved.keys).union(debounced.keys) {
            savedExports[id] = nil
            debouncedExports[id] = nil
        }
        for workspaceID in pending.keys {
            // A read/encode already executing off-main cannot be cancelled by
            // cancelling its waiter. Invalidate it before the synchronous drain
            // so it cannot overwrite the termination snapshot later.
            WorkspaceAutoExportGate.shared.retire(workspaceID: workspaceID.uuidString)
        }
        guard !pending.isEmpty else { return 0 }
        guard !shouldSkipAutoExport() else {
            AuditLoggingSeam.required.audit(.workspaceExported, category: "Persistence", fields: [
                "result": "skipped",
                "reason": "launch_flag"
            ], level: .debug)
            return 0
        }

        // Validate each original owner before saving. A store recreated at the
        // same path is a different authority, even if the old context survives.
        var savedContexts = Set<ObjectIdentifier>()
        var exported = 0
        // Save and admit every entry first, so one store copy per container,
        // taken afterwards, holds all of them (pacing can leave many pending).
        var admittedEntries: [(workspaceID: UUID, entry: PendingExport, context: ModelContext,
                               container: ModelContainer)] = []
        for (workspaceID, entry) in pending {
            guard let context = entry.context,
                  let container = entry.source.resolve(workspaceID: workspaceID.uuidString) else { continue }
            if workspaceIDs != nil && context.hasChanges {
                savedExports[workspaceID] = entry
                continue
            }
            let owner = ObjectIdentifier(context)
            if savedContexts.insert(owner).inserted {
                saveWithoutAutoExport(modelContext: context,
                    auditFields: ["operation": "pending_export_drain"])
            }
            do {
                try PluginCredentialEvidenceUpgrade.admit(workspace: entry.workspace, context: context)
                admittedEntries.append((workspaceID, entry, context, container))
            } catch {
                savedExports[workspaceID] = entry
                AuditLoggingSeam.required.audit(.workspaceExported, category: "Persistence", fields: [
                    "result": "auto_export_failed", "operation": "pending_export_drain_saved_rows",
                    "workspace_id": workspaceID.uuidString, "error_type": String(describing: type(of: error))
                ], level: .error)
            }
        }
        var captures: [ObjectIdentifier: Result<WorkspaceSavedExportSnapshot.CapturedStore, Error>] = [:]
        for (workspaceID, entry, context, container) in admittedEntries {
            defer { withExtendedLifetime(container) {} }
            do {
                // Use only stable IDs and freshly read committed rows, even
                // after successful saves: an old context may have invalidated
                // lazy relationship snapshots after rollback or replacement.
                let key = ObjectIdentifier(container)
                guard let prepared = try WorkspaceSavedAutoExport.prepareForTermination(
                    container: container, workspaceID: workspaceID, captured: {
                        if let cached = captures[key] { return try cached.get() }
                        let result = Result { try WorkspaceSavedExportSnapshot.capture(container: container,
                            workspaceID: workspaceID.uuidString) }
                        captures[key] = result
                        return try result.get()
                    }),
                      entry.source.resolve(workspaceID: workspaceID.uuidString) != nil,
                      let url = WorkspaceConfigManager.autoExportTarget(for: prepared.config.primaryPath).url else { continue }
                guard registerMirror(path: prepared.config.primaryPath, workspaceID: workspaceID,
                    modelContext: context) else { continue }
                let result = WorkspaceConfigManager.writeResult(prepared.config,
                    workspaceID: workspaceID.uuidString, to: url)
                if result.didExport { exported += 1 }
            } catch {
                AuditLoggingSeam.required.audit(.workspaceExported, category: "Persistence", fields: [
                    "result": "auto_export_failed", "operation": "pending_export_drain_saved_rows",
                    "workspace_id": workspaceID.uuidString, "error_type": String(describing: type(of: error))
                ], level: .error)
            }
        }
        return exported
    }

    public nonisolated static func shouldSkipAutoExport(
        arguments: [String] = ProcessInfo.processInfo.arguments,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        if arguments.contains("--skip-workspace-auto-export") ||
            arguments.contains("--skip-workspace-recovery") {
            return true
        }
        return ["1", "true", "yes"].contains(
            environment["ASTRA_SKIP_WORKSPACE_AUTO_EXPORT"]?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
        )
    }
}
