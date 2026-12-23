import Foundation
import SwiftData
import ASTRACore
import ASTRAModels

extension TaskQueue {
    /// Asks the release rule for every saved reservation, then reads who holds
    /// what from every journal and every ownership event in the store. It
    /// runs on the main actor and its cost grows with the store's history, so
    /// a queue entry point does not repeat a read made a moment earlier in the
    /// same main-actor job: the signal starts its loop with the session it
    /// bound, and an admission pass leaves the read to the acquire it calls.
    /// Before that, sending a new task read three times before returning, a
    /// follow-up twice, and an admission pass twice.
    ///
    /// `processTable` is a read the caller made a moment earlier in the same
    /// main-actor job, which this one answers from instead of walking the
    /// table again. Without it the read is a fresh one.
    @MainActor
    func refreshResourceOwnership(in context: ModelContext, reusing processTable: RuntimeProcessTableReading? = nil) {
        #if DEBUG
        observedOwnershipReadCount += 1
        #endif
        let store = RuntimeExecutionOwner.store(in: context)
        resourceOwnershipStore = store
        waitingBanners = [:]
        ownershipProcessTable = processTable ?? RuntimeProcessTableReading(read: readProcessTable)
        // Taken before the read, so a journal written during it is read next time.
        ownershipJournalStamp = Self.journalStamp(store)
        do {
            try RuntimeReservationRelease.reconcile(in: store, context: context, observe: ownershipProcessTable.observe)
            persistedResourceLocks = try RuntimeResourceOwnership.claims(in: store, context: context, audits: .shared)
            resourceOwnershipReadFailed = false
        } catch {
            // Preserve the last known holds. Unreadable authority never grants admission.
            resourceOwnershipReadFailed = true
        }
    }

    /// What binding the store session does about ownership. A bind that
    /// admits or dispatches reads. Lifecycle registration does neither, and
    /// the work it registers reads on entry, so it reads only when the last
    /// read failed.
    ///
    /// A read that fails is made once more. The entry point behind a failed
    /// read used to read again by passing a second bind, and that second read
    /// is what cleared a failure that did not last, such as a release whose
    /// save failed after it was written. A failed read admits nothing and the
    /// waiting loop reads again only when a reservation ends or the journal
    /// folder changes, so without the second try a follow-up's send, which
    /// passes one bind, could wait for the next queue entry.
    @MainActor
    func readOwnershipForBind(in context: ModelContext, required: Bool) {
        guard required || resourceOwnershipReadFailed else { return }
        refreshResourceOwnership(in: context)
        if required, resourceOwnershipReadFailed { refreshResourceOwnership(in: context) }
    }

    /// The loop that keeps a request waiting never refreshed ownership, so a
    /// holder whose process exited was noticed only when something else woke
    /// the queue. A counted pass, not a timer: every tenth pass of a loop
    /// that parks for half a second. Only the release rule is asked; the full
    /// ownership read follows when it ended a reservation. The pass after it
    /// asks admission again too, for what changed without a signal (see
    /// `TaskQueue+WaitingPass`).
    @MainActor
    func refreshOwnershipWhileWaiting(blocked: Bool, in context: ModelContext) {
        guard blocked else {
            waitingOwnershipPasses = 0; waitingBanners = [:]; ownershipProcessTable = RuntimeProcessTableReading(read: readProcessTable)
            return
        }
        waitingOwnershipPasses += 1
        guard waitingOwnershipPasses % Self.waitingOwnershipRefreshInterval == 0 else { return }
        // What a banner says is asked again on the pass that asks the rule,
        // from the one process-table read that pass makes for the whole
        // lineage of every holder. A walk per retained execution, here and
        // again for the banner, held the main actor for seconds.
        waitingBanners = [:]
        ownershipProcessTable = RuntimeProcessTableReading(read: readProcessTable)
        admissionInputsGeneration &+= 1
        let store = RuntimeExecutionOwner.store(in: context)
        let ended = (try? RuntimeReservationRelease.reconcile(in: store, context: context, observe: ownershipProcessTable.observe)) ?? 0
        // A release this process did not make, by the rule or by a person's
        // decision in another ASTRA instance on the same store, leaves the
        // rule nothing to end here and the locks read earlier in place. It
        // does change the journal folder. So on every sixth asking pass,
        // about thirty seconds, the folder's change time is compared with the
        // one seen at the last full read, and ownership is read again when it
        // moved. The full read is too slow for every pass.
        let foreign = waitingOwnershipPasses % (Self.waitingOwnershipRefreshInterval * Self.foreignReleaseCheckInterval) == 0
            && Self.journalStamp(store) != ownershipJournalStamp
        // The full read follows in the same job, so it answers from this
        // pass's process table rather than walking it a second time.
        if ended > 0 || foreign { refreshResourceOwnership(in: context, reusing: ownershipProcessTable) }
    }
    static let waitingOwnershipRefreshInterval = 10
    static let foreignReleaseCheckInterval = 6
    /// When the journal folder last gained, lost or replaced a file.
    static func journalStamp(_ store: RuntimeExecutionOwnerStore) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: store.root.path))?[.modificationDate] as? Date
    }

    @MainActor
    func resourceAccess(for task: AgentTask) -> TaskResourceAccessMode {
        let access = TaskExecutionResourceAdmissionPolicy.effectiveWorkspaceAccess(
            TaskExecutionResourceClaimResolver.workspaceAccess(for: task),
            sandboxEnforcement: sandboxEnforcementProvider()
        )
        return access == .shared ? .readOnly : .write
    }

    @MainActor
    func resourceAccess(for request: TaskTurnRequest?, task: AgentTask) -> TaskResourceAccessMode {
        let persisted = TaskExecutionResourceClaimResolver.workspaceClaim(
            for: request,
            task: task
        )?.access ?? .exclusive
        let access = TaskExecutionResourceAdmissionPolicy.effectiveWorkspaceAccess(
            persisted,
            sandboxEnforcement: sandboxEnforcementProvider()
        )
        return access == .shared ? .readOnly : .write
    }

    @MainActor
    func resourceKey(for task: AgentTask) -> String {
        TaskExecutionResourceClaimResolver.workspaceClaim(for: nil, task: task)?.key
            ?? "task:\(task.id.uuidString)"
    }

    @MainActor
    func resourceKey(for request: TaskTurnRequest?, task: AgentTask) -> String {
        TaskExecutionResourceClaimResolver.workspaceClaim(for: request, task: task)?.key
            ?? resourceKey(for: task)
    }

    @MainActor
    func resourceLockClaims(
        for request: TaskTurnRequest?,
        task: AgentTask,
        runMode: String,
        fallbackAccess: TaskResourceAccessMode? = nil,
        sandboxEnforcement: ExecutionSandboxEnforcement? = nil
    ) -> [TaskResourceLockClaim] {
        TaskExecutionResourceAdmissionPolicy.lockClaims(
            for: request,
            task: task,
            runMode: runMode,
            fallbackAccess: fallbackAccess,
            sandboxEnforcement: sandboxEnforcement ?? sandboxEnforcementProvider()
        )
    }

    @MainActor
    func canAcquireResourceLocks(_ claims: [TaskResourceLockClaim]) -> Bool {
        !resourceOwnershipReadFailed && !claims.isEmpty && TaskExecutionResourceBroker.canAcquire(
            claims,
            active: activeResourceLocks
        )
    }

    @MainActor
    func canAdmitResourceClaims(
        for candidate: ExecutionRequestAdmissionScheduler.Candidate,
        in projection: ExecutionRequestAdmissionScheduler.Projection,
        dispatchedRequestIDs: Set<UUID>,
        activeTaskIDs: Set<UUID>
    ) -> Bool {
        let inherited = continuingOwnerClaims(task: candidate.task, request: candidate.request)
        let excluded = workspaceContinuationClaims(task: candidate.task, request: candidate.request)
        let available = activeResourceLocks.filter { claim in
            !excluded.contains(claim) && (inherited.isEmpty || claim.taskID != candidate.task.id || claim.requestID == candidate.request.id)
        }
        return !resourceOwnershipReadFailed && TaskExecutionResourceAdmissionPolicy.canAdmit(
            candidate,
            in: projection,
            dispatchedRequestIDs: dispatchedRequestIDs,
            activeTaskIDs: activeTaskIDs,
            activeClaims: available,
            inheritedClaims: inherited,
            sandboxEnforcement: sandboxEnforcementProvider()
        )
    }

    @MainActor
    func continuingOwnerClaims(task: AgentTask, request: TaskTurnRequest?) -> [TaskResourceLockClaim] {
        guard !activeTasks.contains(task.id), let context = task.modelContext,
              let saved = try? RuntimeExecutionOwner.existing(task: task, context: context),
              RuntimeCompletedUserTurnContinuation.permits(saved, task: task, request: request, context: context)
                || RuntimeWorkspaceContinuation.resumesPreparation(saved, task: task, request: request, context: context) else { return [] }
        // An owner whose reservation ended keeps no place in line for it.
        return saved.resourcesReleased == true ? [] : saved.resourceClaims ?? []
    }

    @MainActor
    private func workspaceContinuationClaims(task: AgentTask, request: TaskTurnRequest?) -> Set<TaskResourceLockClaim> {
        guard !activeTasks.contains(task.id), let context = task.modelContext else { return [] }
        do {
            let saved = try RuntimeExecutionOwner.existing(task: task, context: context)
            return try RuntimeWorkspaceContinuation.admission(task: task, request: request, previous: saved,
                context: context)?.excludedClaims ?? []
        } catch { return [] }
    }

    @MainActor
    func canAcquireResourceLocks(_ claims: [TaskResourceLockClaim], task: AgentTask?, context: ModelContext?) -> Bool {
        guard let task, let context else { return canAcquireResourceLocks(claims) }
        let ids = Set(claims.compactMap(\.requestID))
        guard ids.count == 1, let id = ids.first,
              let request = try? TaskTurnRequestRepository.request(id: id, in: context) else {
            return canAcquireResourceLocks(claims)
        }
        let inherited = continuingOwnerClaims(task: task, request: request)
        let excluded = workspaceContinuationClaims(task: task, request: request)
        let available = activeResourceLocks.filter { claim in
            !excluded.contains(claim) && (inherited.isEmpty || claim.taskID != task.id || claim.requestID == id)
        }
        return !resourceOwnershipReadFailed && TaskExecutionResourceBroker.canAcquire(claims, active: available)
    }

    /// A worker that returned before its stopped run's process group emptied
    /// could not give up its lease, and nothing asks for it again. Admission
    /// passes over the task's own earlier lease, so without this it stayed and
    /// blocked other tasks after the reservation itself had ended. Only a lease
    /// the settled receipt still covers is dropped; the receipt keeps its claims.
    @MainActor
    func retireSettledLocalLeases(of task: AgentTask?, in context: ModelContext?) {
        guard let task, let context, !activeTasks.contains(task.id) else { return }
        let earlier = localResourceLocks.filter { $0.taskID == task.id }
        guard !earlier.isEmpty,
              (try? RuntimeResourceOwnership.canRetireLocalClaims(earlier, task: task, context: context)) == true else { return }
        localResourceLocks.removeAll { $0.taskID == task.id }
        wedgedLeaseReclaimer.cancel(taskID: task.id)
        // Saved with the successor's acquisition, which follows at once.
        recordResourceLockEvents(type: TaskResourceLockEventTypes.released, auditEvent: .resourceLockReleased,
            task: task, claims: earlier, status: "released", reason: "settled_turn_durable_owner_retained",
            modelContext: context, autoExport: false, saves: false)
    }

    @MainActor
    func canAcquireResourceLock(
        for task: AgentTask,
        resourceKey: String? = nil,
        accessMode: TaskResourceAccessMode
    ) -> Bool {
        canAcquireResourceLocks([
            TaskResourceLockClaim(
                taskID: task.id,
                resourceKey: resourceKey ?? self.resourceKey(for: task),
                accessMode: accessMode,
                runMode: "probe"
            )
        ])
    }

    @MainActor
    @discardableResult
    func acquireResourceLockIfAvailable(
        task: AgentTask,
        resourceKey: String? = nil,
        accessMode: TaskResourceAccessMode,
        runMode: String,
        modelContext: ModelContext? = nil
    ) -> TaskResourceLockClaim? {
        let claim = TaskResourceLockClaim(
            taskID: task.id,
            resourceKey: resourceKey ?? self.resourceKey(for: task),
            accessMode: accessMode,
            runMode: runMode
        )
        return acquireResourceLocksIfAvailable([claim], task: task, modelContext: modelContext)?.first
    }

    @MainActor
    func releaseResourceLock(
        _ claim: TaskResourceLockClaim,
        task: AgentTask,
        modelContext: ModelContext? = nil
    ) {
        releaseResourceLocks([claim], task: task, modelContext: modelContext)
    }

    /// The line on a waiting task: who holds the folder it waits for and the
    /// one thing in the way, as the release rule answers now
    /// (`RuntimeWorkspaceReviewWording.banner`). The loop that keeps a request
    /// waiting asks for it twice a second, and the answer can cost a lease, a
    /// lineage read and a look at the process table, which it shares with the
    /// release rule's last pass (`ownershipProcessTable`). So it is kept per holder
    /// until ownership is next refreshed or the rule is next asked, which is
    /// also when it can change. `request` and `task` say who waits: a request
    /// nobody can decide for is not told that it waits for the person.
    @MainActor
    func resourceBlockerSummary(_ claims: [TaskResourceLockClaim], modelContext: ModelContext,
                                request: TaskTurnRequest? = nil, task: AgentTask? = nil) -> String {
        let conflicts = TaskExecutionResourceBroker.conflicts(requested: claims, active: activeResourceLocks)
        let folders = RuntimeWorkspaceReviewWording.folders(conflicts.first.map { [$0.requested] } ?? claims)
        if resourceOwnershipReadFailed { return RuntimeWorkspaceReviewWording.unreadableBanner(folders: folders) }
        func title(_ holderID: UUID) -> String? {
            try? modelContext.fetch(FetchDescriptor<AgentTask>(predicate: #Predicate { $0.id == holderID })).first?.title
        }
        // Anything that is not a folder keeps the plain line.
        guard !conflicts.isEmpty, !folders.isEmpty else {
            return TaskExecutionResourceBroker.blockerSummary(requested: claims, active: activeResourceLocks, holderTitle: title)
        }
        // Every lock on a folder this request names, once each, the first
        // conflict first. Copies of one task can hold different folders. One that is still at work is the one to name:
        // nothing can be decided, here or in "Review workspace", until it ends.
        var first: String?
        // One run can hold several of these locks; it counts once.
        var holders = Set<UUID>()
        var unreadable = false
        var asked: Set<TaskResourceLockClaim> = []
        for conflict in conflicts where !RuntimeWorkspaceReviewWording.folders([conflict.requested]).isEmpty
            && asked.insert(conflict.holder).inserted {
            let answer = waitingBanner(for: conflict, modelContext: modelContext, request: request, task: task, title: title)
            if answer.active { return answer.text }
            first = first ?? answer.text
            holders.formUnion(answer.holders)
            unreadable = unreadable || answer.unreadable
        }
        // Every folder of the conflicts asked about, not only the first.
        let held = RuntimeWorkspaceReviewWording.folders(conflicts.filter { asked.contains($0.holder) }.map(\.requested))
        // A holder ASTRA cannot read is something nobody can decide past, so it is said first.
        if unreadable, holders.count > 1 { return RuntimeWorkspaceReviewWording.unreadableBanner(folders: held) }
        // With several earlier runs in the way, no one of them says when this starts.
        guard holders.count > 1 else {
            return first ?? TaskExecutionResourceBroker.blockerSummary(requested: claims, active: activeResourceLocks, holderTitle: title)
        }
        let decidable = !asked.contains { $0.taskID == task?.id }
            && (request.flatMap { waiting in task.map { RuntimeWorkspaceReview.qualifies(waiting, task: $0, context: modelContext) } } ?? false)
        return RuntimeWorkspaceReviewWording.severalHolders(holders.count, folders: held, decidable: decidable)
    }

    /// The line for one lock, whether its holder is itself at work, and the
    /// saved runs that hold it. A holder ASTRA cannot read counts as one.
    @MainActor
    private func waitingBanner(for conflict: TaskExecutionResourceBroker.Conflict, modelContext: ModelContext,
                               request: TaskTurnRequest?, task: AgentTask?,
                               title: (UUID) -> String?) -> (text: String, active: Bool, holders: Set<UUID>, unreadable: Bool) {
        let folders = RuntimeWorkspaceReviewWording.folders([conflict.requested])
        let overlap = TaskExecutionResourceBroker.containment(holder: conflict.holder, requested: conflict.requested)
        // "Review workspace" decides about other tasks, for a request a person
        // wrote. A task that waits for its own earlier run, and a caller that
        // does not say which request waits, are told the fact, not told to act.
        let decidable = conflict.holder.taskID != task?.id
            && (request.flatMap { waiting in task.map { RuntimeWorkspaceReview.qualifies(waiting, task: $0, context: modelContext) } } ?? false)
        // Kept by the lock itself, so a kept answer reads no journal.
        let key = WaitingBannerKey(holder: conflict.holder, folders: folders, decidable: decidable, overlap: overlap)
        if let kept = waitingBanners[key] { return kept }
        func keep(_ text: String, active: Bool, holders: Set<UUID> = [UUID()],
                  unreadable: Bool = false) -> (text: String, active: Bool, holders: Set<UUID>, unreadable: Bool) {
            waitingBanners[key] = (text, active, holders, unreadable)
            return (text, active, holders, unreadable)
        }
        // A lock a worker in this process holds is a task at work, whatever its saved record says.
        guard persistedResourceLocks.contains(conflict.holder), !localResourceLocks.contains(conflict.holder) else {
            return keep(RuntimeWorkspaceReviewWording.banner(holder: title(conflict.holder.taskID), folders: folders,
                blockers: [.taskWorking], overlap: overlap), active: true)
        }
        // A saved lock whose record is missing or cannot be read is not a task
        // at work: nobody can be waited for, and nothing can be decided.
        guard let store = resourceOwnershipStore, let saved = try? store.records() else {
            return keep(RuntimeWorkspaceReviewWording.unreadableBanner(folders: folders), active: false, unreadable: true)
        }
        // A released record keeps its claims; only a current holder answers.
        let records = saved.filter { RuntimeResourceOwnership.retainsResources($0) && $0.resourceClaims?.contains(conflict.holder) == true }
        // Copies of one task can hold the same lock. Each is asked: one that is
        // at work is the one to name, and otherwise the first.
        var chosen: (record: RuntimeExecutionOwnerRecord, owner: AgentTask, blockers: [RuntimeReservationRelease.Blocker])?
        var told = Set<UUID>()
        var untold = false
        for record in records {
            // Every current holder counts, also one whose task cannot be told.
            told.insert(record.executionID)
            guard let owner = try? RuntimeReservationRelease.owner(of: record, context: modelContext) else { untold = true; continue }
            // An answer that cannot be read is something ASTRA cannot confirm.
            let blockers = (try? RuntimeReservationRelease.standing(record, task: owner, store: store, context: modelContext,
                observe: ownershipProcessTable.observe)) ?? [.lineageUnreadable]
            if blockers.contains(where: \.holderIsActive) { chosen = (record, owner, blockers); break }
            chosen = chosen ?? (record, owner, blockers)
        }
        // A record whose task cannot be told is not a task at work, and not one to decide about.
        guard let chosen else {
            return keep(RuntimeWorkspaceReviewWording.unreadableBanner(folders: folders), active: false,
                holders: told.isEmpty ? [UUID()] : told, unreadable: true)
        }
        var jobs: [String: RuntimeWorkspaceReviewWording.SSHJob] = [:]
        if chosen.blockers.contains(where: { if case .sshJobs = $0 { true } else { false } }) {
            for (id, name) in RuntimeWorkspaceRemoteJobs.names(task: chosen.owner, owner: chosen.record, context: modelContext) {
                jobs[id] = .init(label: name.label, host: name.host)
            }
        }
        let active = chosen.blockers.contains(where: \.holderIsActive)
        return keep(RuntimeWorkspaceReviewWording.banner(holder: chosen.owner.title, folders: folders, blockers: chosen.blockers,
            jobs: jobs, decidable: decidable, overlap: overlap), active: active, holders: told, unreadable: untold)
    }

    @MainActor
    func recordResourceLockEvent(
        type: String,
        auditEvent: AuditEvent,
        task: AgentTask,
        claim: TaskResourceLockClaim,
        status: String,
        reason: String? = nil,
        modelContext: ModelContext?,
        autoExport: Bool = true,
        saves: Bool = true
    ) {
        TaskResourceLockEventRecorder.record(
            type: type,
            auditEvent: auditEvent,
            task: task,
            claim: claim,
            status: status,
            reason: reason,
            modelContext: modelContext,
            activeClaims: activeResourceLocks,
            autoExport: autoExport,
            saves: saves
        )
    }

    /// One lock event per claim, saved together unless `saves` is false: a
    /// lease's events are the same events in the same order either way, and
    /// each separate save made the next event reload the task's whole history.
    /// See `TaskResourceLockEventRecorder.persist`.
    @MainActor
    func recordResourceLockEvents(
        type: String,
        auditEvent: AuditEvent,
        task: AgentTask,
        claims: [TaskResourceLockClaim],
        status: String,
        reason: String? = nil,
        modelContext: ModelContext?,
        autoExport: Bool,
        saves: Bool = true
    ) {
        guard !claims.isEmpty else { return }
        for claim in claims {
            recordResourceLockEvent(type: type, auditEvent: auditEvent, task: task, claim: claim, status: status,
                reason: reason, modelContext: modelContext, autoExport: false, saves: false)
        }
        if saves, let modelContext {
            TaskResourceLockEventRecorder.persist(task: task, modelContext: modelContext, autoExport: autoExport)
        }
    }
}

/// One banner per holder, folder and kind of waiter.
struct WaitingBannerKey: Hashable {
    let holder: TaskResourceLockClaim
    let folders: [String]
    let decidable: Bool
    let overlap: String?
}
