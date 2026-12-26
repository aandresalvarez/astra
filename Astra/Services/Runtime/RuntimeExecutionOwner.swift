import Foundation
import SwiftData
import ASTRACore
import ASTRAModels
import ASTRAPersistence

/// One fenced owner spans admission, automatic recovery and final settlement.
/// Its protected journal owns launch authorization; the typed events explain it.
@MainActor
final class RuntimeExecutionOwner {
    private static var active: Set<String> = []
    private static let memoryStores = NSMapTable<ModelContainer, NSURL>.weakToStrongObjects()
    private let key: String
    private var lease: RuntimeExecutionOwnerStore.Lease?
    private(set) var record: RuntimeExecutionOwnerRecord
    let isRecovery: Bool
    var receiptURL: URL? { lease?.recordURL }
    var remoteWorkExcluded = false
    /// The checkout this launch works in, as it was when the launch was
    /// admitted. The task can move to another one while the run waits.
    var launchCheckout: String?
    private var projectCommandDecision: Bool?
    private let task: AgentTask
    private let context: ModelContext
    private var run: TaskRun?
    var settlementScope: RuntimeSettlementExecutionScope?
    private var writeFailed = false
    private let admittedAt = ContinuousClock.now
    private let initialWallTimeAllowance: TimeInterval
    private let initialTokensSpent: Int

    private init(key: String, lease: RuntimeExecutionOwnerStore.Lease, record: RuntimeExecutionOwnerRecord,
                 isRecovery: Bool, task: AgentTask, context: ModelContext) {
        self.key = key; self.lease = lease; self.record = record
        self.isRecovery = isRecovery; self.task = task; self.context = context
        self.initialTokensSpent = record.limits.tokensSpent
        self.initialWallTimeAllowance = record.limits.secondsRemaining
    }

    static func store(in context: ModelContext) -> RuntimeExecutionOwnerStore {
        let configuration = context.container.configurations.first!
        if configuration.isStoredInMemoryOnly {
            if let root = memoryStores.object(forKey: context.container) { return .init(root: root as URL) }
            let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("astra-test-execution-owners-" + UUID().uuidString)
            memoryStores.setObject(root as NSURL, forKey: context.container)
            return .init(root: root)
        }
        let root = configuration.url.deletingLastPathComponent().appendingPathComponent("runtime-owners")
        RuntimeProviderResourceRegistry.register(root)
        return .init(root: root)
    }

    /// - Parameter sharingID: Every task with `task`'s portable ID, when the
    ///   caller has already fetched them all (`RuntimeTaskOwnerJournal.legacyOwner`).
    /// - Parameter journal: The store on disk when nil; see `RuntimeTaskOwnerJournal.read`.
    static func existing(
        task: AgentTask, context: ModelContext, sharingID: [AgentTask]? = nil,
        journal: (any RuntimeExecutionOwnerJournalSource)? = nil
    ) throws -> RuntimeExecutionOwnerRecord? {
        let record = try RuntimeTaskOwnerJournal.read(task: task, context: context, sharingID: sharingID, journal: journal)
        guard record == nil || record?.taskID == task.id else { throw RuntimeExecutionOwnerStore.Failure.unreadable }
        return record.map { reconciledCompletion($0, task: task) }
    }

    // Settlement can finish after an app crash between the OS receipt and finish().
    // Only the durable matching run plus the bound OS receipt may close that window.
    private static func reconciledCompletion(_ saved: RuntimeExecutionOwnerRecord, task: AgentTask) -> RuntimeExecutionOwnerRecord {
        var record = saved
        if task.status == .completed, let runID = record.runID,
           task.runs.contains(where: { $0.id == runID && $0.status == .completed }) {
            record.state = .finished
            if record.canBeginNewTurn { return record }
        }
        return saved
    }

    static func requiresExistingReceipt(_ task: AgentTask) -> Bool {
        // An audit event can require verification, but can never grant a lease.
        // A restored database must not treat a missing sidecar as a fresh task.
        if hasOwnOwnershipAudit(task) { return true }
        guard !task.runs.isEmpty || task.hasProviderSession else { return false }
        if startsFromInheritedHistory(task) { return false }
        // History from before the journal is admitted only on an older app's own settlement.
        return RuntimeRecoveryLegacyReconciliation.settledRun(of: task) == nil
    }

    /// A fork copies its source's runs and ownership audits, but none of that
    /// execution was ever this task's: its source's receipt settled it, and a fork
    /// starts with no provider session. Until the fork runs work of its own,
    /// which writes its first receipt and an audit naming it, there is nothing
    /// a missing receipt could fail to prove stopped.
    ///
    /// The boundary is the fork's checkpoint event, as for its prompt history:
    /// forks from before checkpoint events stored a run count in
    /// `forkedAtRunIndex`, so it alone cannot tell copied runs from the fork's
    /// own. Without a checkpoint the fork stays under legacy reconciliation.
    static func startsFromInheritedHistory(_ task: AgentTask) -> Bool {
        guard task.forkedFromID != nil, !task.hasProviderSession,
              task.runs.count <= task.forkedAtRunIndex + 1,
              let checkpoint = TaskHistoryRead.events(for: task, ofTypes: [TaskEventTypes.Task.checkpoint.rawValue])
                  .filter({ $0.type == TaskEventTypes.Task.checkpoint.rawValue && $0.run != nil })
                  .max(by: { $0.timestamp < $1.timestamp }),
              let checkpointRun = checkpoint.run else { return false }
        // Copied runs started before the fork was made; one started since is the fork's own.
        guard !task.runs.contains(where: { $0.id != checkpointRun.id && $0.startedAt >= checkpoint.timestamp }) else { return false }
        return !hasOwnOwnershipAudit(task)
    }

    private struct OwnershipAuditSubject: Decodable { let taskID: UUID }

    /// Copied audits name the task that wrote them. An audit this app cannot
    /// attribute counts as the task's own, so it still requires a receipt.
    private static func hasOwnOwnershipAudit(_ task: AgentTask) -> Bool {
        TaskHistoryRead.events(for: task, ofTypes: [TaskEventTypes.System.runtimeExecutionOwnership.rawValue]).contains { event in
            guard event.type == TaskEventTypes.System.runtimeExecutionOwnership.rawValue else { return false }
            guard let subject = try? JSONDecoder().decode(OwnershipAuditSubject.self, from: Data(event.payload.utf8)) else { return true }
            return subject.taskID == task.id
        }
    }

    static func inspection(task: AgentTask, context: ModelContext,
                           journal: (any RuntimeExecutionOwnerJournalSource)? = nil) throws -> RuntimeSessionInspection? {
        guard let record = try existing(task: task, context: context, journal: journal) else { return nil }
        return .inspect(record, ownedHere: active.contains(key(taskID: task.id, context: context)))
    }

    enum RetryDecision { case legacy, continuation, blocked }

    /// Read first, before Retry changes usage, enqueues a turn or resets state.
    static func retryDecision(task: AgentTask, context: ModelContext) -> RetryDecision {
        do {
            let lease = try RuntimeTaskOwnerJournal.acquire(task: task, context: context)
            defer { withExtendedLifetime(lease) {} }
            guard let record = try existing(task: task, context: context) else {
                if requiresExistingReceipt(task) {
                    report("The saved execution receipt is missing. ASTRA cannot verify that earlier work stopped, so Retry is blocked.", task: task, context: context, pause: true)
                    return .blocked
                }
                return .legacy
            }
            let here = active.contains(key(taskID: task.id, context: context))
            if !here && record.canReplace { return .continuation }
            let inspection = RuntimeSessionInspection.inspect(record, ownedHere: here)
            report(replacementBlockedMessage(record, inspection: inspection), task: task, context: context, pause: !here)
            return .blocked
        } catch RuntimeExecutionOwnerStore.Failure.busy {
            report("The existing execution owner is still active. No competing recovery was queued.", task: task, context: context)
            return .blocked
        } catch {
            report("The saved recovery owner could not be read. Retry is blocked so it cannot compete with earlier work.", task: task, context: context, pause: true)
            return .blocked
        }
    }

    /// Startup does not turn loss of its old UI connection into stop proof.
    static func preserveUnresolvedSession(task: AgentTask, context: ModelContext, reportStatus: Bool, autoExport: Bool = true) -> Bool {
        do {
            guard let record = try existing(task: task, context: context) else { return false }
            if record.canReplace || record.canBeginNewTurn
                || record.canRecoverPreparation { return false }
            if reportStatus {
                report(RuntimeSessionInspection.inspect(record, ownedHere: false).message, task: task, context: context, pause: true, autoExport: autoExport)
            }
            return true
        } catch {
            if reportStatus { report("The saved execution owner is unreadable. ASTRA preserved this session and blocked replacement work.", task: task, context: context, pause: true, autoExport: autoExport) }
            return true
        }
    }

    static func acquire(task: AgentTask, context: ModelContext, maxRunSeconds: TimeInterval,
                        newUserTurn: Bool = false, newUserRequest: Bool = false, launchTask: AgentTask? = nil,
                        userRequest: TaskTurnRequest? = nil,
                        resourceClaims: [TaskResourceLockClaim]? = nil) -> RuntimeExecutionOwner? {
        let key = key(taskID: task.id, context: context)
        do {
            guard !active.contains(key) else { throw RuntimeExecutionOwnerStore.Failure.busy }
            let store = store(in: context)
            let admission = try store.acquireAdmission()
            defer { withExtendedLifetime(admission) {} }
            let lease = try RuntimeTaskOwnerJournal.acquire(task: task, context: context)
            let claims = resourceClaims ?? TaskExecutionResourceAdmissionPolicy.lockClaims(
                for: nil, task: task, runMode: "runtime", fallbackAccess: .write, sandboxEnforcement: .off)
            let protectedPrevious = try lease.read()
            let previous = protectedPrevious.map { reconciledCompletion($0, task: task) }
            let workspaceAdmission = try RuntimeWorkspaceContinuation.admission(task: task, request: userRequest, previous: previous, context: context, claims: claims)
            defer { withExtendedLifetime(workspaceAdmission) {} }
            let held = try RuntimeResourceOwnership.claims(in: store, context: context, excluding: task.id, excludingOwner: task.persistentModelID, audits: .shared)
            guard TaskExecutionResourceBroker.canAcquire(claims, active: held.filter { workspaceAdmission?.excludedClaims.contains($0) != true }) else {
                report(TaskExecutionResourceBroker.blockerSummary(requested: claims, active: held)
                    + " Previous execution cleanup is not yet confirmed.", task: task, context: context, pause: true)
                return nil
            }
            guard previous == nil || previous?.taskID == task.id else { throw RuntimeExecutionOwnerStore.Failure.unreadable }
            if previous == nil, requiresExistingReceipt(task) {
                report("The saved execution receipt is missing. ASTRA preserved this task and blocked replacement work.", task: task, context: context, pause: true)
                return nil
            }
            // A fork's copied runs were settled by its source, not by an older app.
            let legacyRun = previous == nil && !startsFromInheritedHistory(task)
                ? RuntimeRecoveryLegacyReconciliation.settledRun(of: task) : nil
            let resumesWorkspace = workspaceAdmission != nil && previous.map { RuntimeWorkspaceContinuation.resumesPreparation($0, task: task, request: userRequest, context: context) } == true
            let continuesOwner = resumesWorkspace || (previous.map {
                RuntimeCompletedUserTurnContinuation.permits($0, task: task, request: userRequest, context: context)
            } ?? false)
            if continuesOwner, let previous {
                // Unlaunched preparation retains the timeout observation without
                // copying its stop proof. Recheck SSH work for that lineage too.
                let lineage = [previous] + (try store.retainedExecutions(of: previous))
                if lineage.contains(where: { $0.stopProof?.groupObservedEmptyAt != nil }) {
                    try RuntimeWorkspaceContinuation.requireNoKnownRemoteWork(task: task, context: context)
                }
            }
            if let previous {
                // A container of an earlier attempt that Docker has not
                // confirmed stopped holds the checkout for every kind of next
                // attempt, a follow-up to an attempt that never launched too.
                guard previous.preparationContainers == nil else {
                    report(replacementBlockedMessage(previous, inspection: .inspect(previous, ownedHere: false)), task: task, context: context, pause: true)
                    return nil
                }
                if previous.cancellationRequested == true, previous.resourcesReleased != true,
                   !previous.canReplace, !previous.canRecoverPreparation, !continuesOwner {
                    report("The cancelled execution still owns resources because its tools have not been confirmed stopped.",
                        task: task, context: context, pause: true)
                    return nil
                }
                let abandonedBeforeLaunch = previous.canRecoverPreparation
                guard previous.canReplace || abandonedBeforeLaunch
                    || (newUserTurn && previous.canAcceptUserTurn) || continuesOwner else {
                    report(replacementBlockedMessage(previous, inspection: .inspect(previous, ownedHere: false)), task: task, context: context, pause: true)
                    return nil
                }
            }
            guard let app = RuntimeProcessIdentity.read(ProcessInfo.processInfo.processIdentifier) else { throw RuntimeExecutionOwnerStore.Failure.unreadable }
            // A separately authored request gets its own limits after verified
            // cleanup, including when the prior request exhausted its budget.
            // Retry and approved continuations keep the same request's limits.
            let resumesPreparation = resumesWorkspace || (continuesOwner && previous?.continuingUserRequestID == userRequest?.id
                && previous.map { RuntimeCompletedUserTurnContinuation.hasUnlaunchedPreparation($0, task: task, context: context) } == true)
            let startsNewRequest = (continuesOwner && !resumesPreparation) || (newUserRequest && previous?.canAcceptUserTurn == true)
            let recovering = previous != nil && !startsNewRequest
            let configuration = launchTask ?? task
            let limits = recovering ? previous!.limits : RuntimeRecoveryLimits(
                tokenCeiling: AgentRuntimeProcessRunner.effectiveTokenBudget(for: configuration),
                turnsRemaining: configuration.maxTurns > 0 ? configuration.maxTurns : Int.max,
                secondsRemaining: maxRunSeconds > 0 ? maxRunSeconds : .greatestFiniteMagnitude,
                tokensSpent: 0, costSpent: 0)
            var record = RuntimeExecutionOwnerRecord(taskID: task.id, ownerID: continuesOwner ? previous!.ownerID : UUID(), executionID: UUID(),
                appProcess: app, runtime: recovering ? previous!.runtime : task.resolvedRuntimeID.rawValue, sessionID: recovering ? previous?.sessionID : nil,
                state: .preparing, limits: limits, automaticRestarts: recovering ? previous!.automaticRestarts : 0, updatedAt: Date())
            // Keep the source/run binding if preparation is interrupted again
            // before the worker binds its new attempt. No launch has occurred.
            if resumesPreparation { record.runID = previous?.runID }
            record.taskOwnerID = task.persistentModelID
            record.legacyReferenceOwnerID = previous?.legacyReferenceOwnerID ?? previous?.ownerID
            record.inheritedToolUncertainty = workspaceAdmission != nil || previous?.hasUnverifiedTools == true
                || previous?.stoppedGroupMayEmptyLater == true
            record.workspaceContinuationRequestID = workspaceAdmission?.authorization.requestID ?? previous?.workspaceContinuationRequestID
            if workspaceAdmission != nil { record.continuingUserRequestID = userRequest?.id }
            record.resourceClaims = claims
            if continuesOwner, let previous, previous.endedBeforeLaunch {
                // Nothing to carry forward: retrying an attempt that never
                // launched must not turn it into history that reserves the workspace.
                record.continuingUserRequestID = userRequest?.id
            } else if continuesOwner, let previous {
                try store.retain(protectedPrevious ?? previous)
                record.retainedExecutionHead = previous.executionID
                record.continuingUserRequestID = userRequest?.id
                record.retainedProviderSharedStateKeys = Array(Set((previous.retainedProviderSharedStateKeys ?? [])
                    + [previous.providerSharedStateKey].compactMap { $0 })).sorted()
                record.resourceClaims = RuntimeCompletedUserTurnContinuation.retainingClaims(previous,
                    additional: claims, requestID: userRequest?.id)
            }
            record.resourcesReleased = false
            record.legacySettledRunID = legacyRun?.id
            try lease.save(record) // fail closed before any worker/provider side effect
            setActive(key, true, taskID: task.id)
            if let legacyRun { reportLegacyReconciliation(legacyRun, record: record, task: task, context: context) }
            return .init(key: key, lease: lease, record: record, isRecovery: recovering, task: task, context: context)
        } catch RuntimeExecutionOwnerStore.Failure.busy {
            report("The existing execution owner is still active. No competing attempt was started.", task: task, context: context)
            return nil
        } catch {
            report("Recovery ownership could not be verified or saved. No provider was started.", task: task, context: context, pause: true)
            return nil
        }
    }

    enum SettlementAdmission {
        case acquired(RuntimeExecutionOwner), deferred, unresolved(RuntimeExecutionOwnerStore.Lease)
        var mustDefer: Bool { if case .deferred = self { return true }; return false }
        var owner: RuntimeExecutionOwner? {
            if case .acquired(let owner) = self { return owner }
            return nil
        }
    }

    static func acquireSettlement(task: AgentTask, run: TaskRun, context: ModelContext,
                                  resourceClaims: [TaskResourceLockClaim]? = nil) -> SettlementAdmission {
        let key = key(taskID: task.id, context: context)
        do {
            guard !active.contains(key) else { throw RuntimeExecutionOwnerStore.Failure.busy }
            let store = store(in: context)
            let admission = try store.acquireAdmission()
            defer { withExtendedLifetime(admission) {} }
            let lease = try RuntimeTaskOwnerJournal.acquire(task: task, context: context)
            let saved: RuntimeExecutionOwnerRecord?
            do { saved = try lease.read() } catch { return .unresolved(lease) }
            if let saved, saved.taskID != task.id || saved.runID != run.id { return .deferred }
            guard var saved, saved.settlementInProgress != true,
                  saved.canAcceptUserTurn,
                  saved.cancellationRequested != true || saved.canReplace else { return .unresolved(lease) }
            let claims = resourceClaims ?? saved.resourceClaims ?? TaskExecutionResourceAdmissionPolicy.lockClaims(
                for: nil, task: task, runMode: "settlement", fallbackAccess: .write, sandboxEnforcement: .off)
            let held = try RuntimeResourceOwnership.claims(in: store, context: context, excluding: task.id, excludingOwner: task.persistentModelID, audits: .shared)
            guard TaskExecutionResourceBroker.canAcquire(claims, active: held) else { return .deferred }
            saved.resourceClaims = claims
            saved.resourcesReleased = false
            try lease.save(saved)
            setActive(key, true, taskID: task.id)
            return .acquired(.init(key: key, lease: lease, record: saved, isRecovery: true, task: task, context: context))
        } catch { return .deferred }
    }

    func restoreSession(for runtime: AgentRuntimeID) {
        guard isActive else { return }
        if isRecovery, record.runtime == runtime.rawValue, let session = record.sessionID { task.sessionId = session }
    }

    func bind(run: TaskRun) throws {
        if record.runID != run.id { record.providerLaunchCount = 0; record.runContainer = nil }
        self.run = run; record.runID = run.id
        let runtime = run.runtimeID ?? task.resolvedRuntimeID.rawValue
        if record.runtime != runtime { record.sessionID = nil }
        record.runtime = runtime
        try save(isRecovery ? "Continuing the saved task within its remaining limits." : nil, audit: true)
    }

    var remainingWallTime: TimeInterval {
        let elapsed = admittedAt.duration(to: .now)
        let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        return max(0, min(record.limits.secondsRemaining, initialWallTimeAllowance - seconds))
    }

    func chargeElapsedPreparation() {
        guard isActive else { return }
        record.limits.secondsRemaining = remainingWallTime
        try? save(nil)
    }

    func waitingForProviderState(_ key: AgentRuntimeSharedStateKey) throws {
        guard isActive, record.state == .preparing else { throw RuntimeExecutionOwnerStore.Failure.busy }
        record.preparationStage = "waiting_for_provider"
        record.preparationResource = key.rawValue
        try save(nil, audit: true)
    }

    func recheckLegacyProviderReader(_ block: RuntimeProviderResourceRegistry.Block, bootedAt: Date?) throws -> Bool {
        guard isActive, record.state == .preparing, record.preparationResource == block.key.rawValue,
              record.cancellationRequested != true, record.taskID != block.taskID else { return false }
        return try ProviderSharedStateReadObservation.reconcile(block, in: context, bootedAt: bootedAt)
    }

    func finishedWaitingForProviderState() throws {
        guard isActive, record.state == .preparing, record.cancellationRequested != true else {
            throw RuntimeExecutionOwnerStore.Failure.busy
        }
        record.preparationStage = nil; record.preparationResource = nil
        try save(nil, audit: true)
    }

    func prepareLaunch(sessionID: String? = nil) throws {
        // The containers this very launch prepared do not stand in its way.
        var earlier = record
        earlier.preparationContainers = nil
        let canReplace = earlier.canReplace
        guard !writeFailed, lease != nil, record.cancellationRequested != true,
              record.state == .preparing || canReplace else { throw RuntimeExecutionOwnerStore.Failure.busy }
        let admission = try Self.store(in: context).acquireAdmission()
        defer { withExtendedLifetime(admission) {} }
        let sessionID = RuntimeNativeSessionOwnership.normalized(sessionID)
        try checkNativeSession(sessionID)
        if canReplace {
            // A fallback is a new execution; its uncertainty must not reclaim
            // sessions whose preceding execution has proven tool cleanup.
            record.resourceClaims?.removeAll { $0.resourceKind == .nativeSession }
        }
        retainNativeSession(sessionID)
        record.executionID = UUID(); record.providerProcess = nil; record.stopProof = nil
        record.sessionID = sessionID
        record.state = .launching
        record.preparationStage = nil; record.preparationResource = nil
        try save(nil, audit: true)
    }

    func launched(_ process: AgentExecutionScopedProcess) throws {
        guard let identity = process.executionIdentity else { throw RuntimeExecutionOwnerStore.Failure.unreadable }
        if record.providerProcess != identity {
            record.providerLaunchCount = RuntimeUsageArithmetic.adding(record.providerLaunchCount ?? 0, 1)
        }
        record.providerProcess = identity; record.state = .working
        record.preparationContainers = nil
        try save(nil, audit: true)
    }

    /// Saved before project code can run in a container, so that neither a
    /// failed cleanup nor a crash frees the checkout while that code may write.
    func holdPreparation(container: String, endpoint: String?, mayRun: Bool) throws {
        guard isActive else { throw RuntimeExecutionOwnerStore.Failure.busy }
        let held = RuntimePreparationContainer(name: container, endpoint: endpoint)
        var containers = record.preparationContainers ?? []
        guard containers.contains(held) != mayRun else { return }
        if mayRun { containers.append(held) } else { containers.removeAll { $0 == held } }
        record.preparationContainers = containers.isEmpty ? nil : containers
        try save(nil)
    }

    static func isActive(taskID: UUID, in context: ModelContext) -> Bool { active.contains(key(taskID: taskID, context: context)) }

    func didNotLaunch() { record.state = .notStarted; try? save(nil) }

    func session(_ sessionID: String?) async throws {
        guard isActive else { return }
        guard let sessionID = RuntimeNativeSessionOwnership.normalized(sessionID), record.sessionID != sessionID else { return }
        // A provider may disclose its ID only after launch, or while its final
        // stream is draining. Never lose an earlier ID if this signal differs.
        retainNativeSession(record.sessionID)
        retainNativeSession(sessionID)
        record.sessionID = sessionID
        record.sessionVerificationPending = true
        do {
            // Publish the identity before yielding, so a crash while waiting
            // cannot erase the newly disclosed session reservation.
            try save(nil, audit: true)
            let admission = try await RuntimeNativeSessionOwnership.admission(in: Self.store(in: context))
            defer { withExtendedLifetime(admission) {} }
            guard isActive else { throw RuntimeExecutionOwnerStore.Failure.busy }
            try checkNativeSession(sessionID)
            record.sessionVerificationPending = false
            try save(nil, audit: true)
        } catch {
            record.sessionVerificationPending = true
            record.inheritedToolUncertainty = true
            try? save("The provider's native session ownership could not be verified. ASTRA requested a stop and preserved the affected session reservations. " + error.localizedDescription, audit: true)
            throw error
        }
    }

    private func checkNativeSession(_ sessionID: String?) throws {
        guard let sessionID, let requested = RuntimeNativeSessionOwnership.claim(
            runtime: record.runtime, sessionID: sessionID, taskID: record.taskID) else { return }
        let held = try RuntimeResourceOwnership.claims(in: Self.store(in: context), context: context,
            excluding: task.id, excludingOwner: task.persistentModelID, audits: .shared)
        if let conflict = TaskExecutionResourceBroker.firstConflict(requested: [requested], active: held) {
            let holderID = conflict.holder.taskID
            let candidates = (try? context.fetch(FetchDescriptor<AgentTask>(predicate: #Predicate { $0.id == holderID }))) ?? []
            let holder = candidates.first { candidate in
                guard candidate.persistentModelID != task.persistentModelID,
                      let saved = try? RuntimeTaskOwnerJournal.read(task: candidate, context: context),
                      RuntimeResourceOwnership.retainsResources(saved),
                      let sessions = try? RuntimeNativeSessionOwnership.claims(saved, store: Self.store(in: context)) else { return false }
                return sessions.contains { TaskExecutionResourceBroker.conflicts($0, requested) }
            }
            throw RuntimeNativeSessionOwnership.Conflict(runtime: record.runtime, sessionID: sessionID,
                holder: holderID, holderTitle: holder?.title, workspace: holder?.workspace?.name)
        }
    }

    private func retainNativeSession(_ sessionID: String?) {
        guard let claim = RuntimeNativeSessionOwnership.claim(runtime: record.runtime, sessionID: sessionID, taskID: record.taskID),
              record.resourceClaims?.contains(claim) != true else { return }
        record.resourceClaims = (record.resourceClaims ?? []) + [claim]
    }

    func waitingForInput(_ waiting: Bool) {
        guard isActive else { return }
        guard record.state == .working || record.state == .waitingForInput else { return }
        record.state = waiting ? .waitingForInput : .working
        try? save(waiting ? "The existing provider session is waiting for input. Automatic restart is paused." : nil)
    }

    func stopped(proof: RuntimeExecutionStopProof?, turns: Int, tokens: Int, seconds: TimeInterval) {
        guard isActive else { return }
        guard record.state != .notStarted else { return }
        record.stopProof = proof
        // The process table answered for this Mac while work could also reach
        // another machine. Whatever the outcome of the turn, the jobs found now
        // are the ones a later release must find ended, so a record that goes
        // missing is not an ended job. Saved with the proof, before anything
        // can read that observation, and never replaced later.
        if task.isLive, record.pendingSSHJobSetDigest == nil, proof?.managedSSHOnly != true,
           proof?.localSurvivors != nil, proof?.remoteWorkExcluded == false {
            do {
                if let identity = try RuntimeWorkspaceRemoteJobs.releaseEvidence(task: task, owner: record, context: context).identity {
                    record.pendingSSHJobSetDigest = identity
                }
            } catch { record.pendingSSHJobSetDigest = "unreadable" }
        }
        record.limits.tokensSpent = RuntimeUsageArithmetic.adding(record.limits.tokensSpent, tokens)
        record.limits.turnsRemaining = max(0, record.limits.turnsRemaining - max(1, turns))
        record.limits.secondsRemaining = max(0, record.limits.secondsRemaining - max(0, seconds))
        record.state = proof?.permitsReplacement == true ? .stopped : .unverified
        try? save(nil)
    }

    func authorizeAutomaticRestart() -> Bool {
        guard !writeFailed, lease != nil, record.canReplace, record.automaticRestarts == 0,
              record.limits.tokensSpent < record.limits.tokenCeiling,
              record.limits.turnsRemaining > 0, record.limits.secondsRemaining > 0,
              !Task.isCancelled, task.status == .running, run?.status == .running else { return false }
        record.automaticRestarts += 1
        do { try save("The prior execution and its relevant tools are confirmed stopped. ASTRA will retry once with the task context and remaining limits."); return true }
        catch { return false }
    }

    func permitsSuspendedRecovery(runID: UUID) -> Bool {
        !writeFailed && lease != nil && record.runID == runID
            && record.state == .working
            && record.providerProcess?.presence == .present
    }

    func chargePreparation(seconds: TimeInterval) {
        guard isActive else { return }
        record.limits.secondsRemaining = max(0, record.limits.secondsRemaining - max(0, seconds))
        try? save(nil)
    }

    func reconcileUsage() {
        guard isActive else { return }
        if let run, run.isLive {
            record.limits.tokensSpent = max(record.limits.tokensSpent, RuntimeUsageArithmetic.adding(initialTokensSpent, run.tokensUsed))
        }
        try? save(nil)
    }

    func beginSettlement() throws {
        guard record.settlementInProgress != true else { throw RuntimeExecutionOwnerStore.Failure.busy }
        record.resourcesReleased = false
        record.settlementInProgress = true
        record.settlementLocalWorkStopped = false
        try save(nil, audit: true)
    }

    func completeSettlement(localWorkStopped: Bool, toolsStopped: Bool) throws {
        record.settlementLocalWorkStopped = localWorkStopped
        record.settlementToolsStopped = record.settlementToolsStopped != false && toolsStopped
        record.settlementInProgress = false
        try save(nil)
    }

    func finish() {
        defer { lease = nil; Self.setActive(key, false, taskID: record.taskID) }
        guard lease != nil else { return }
        if !record.hasProviderLaunch { chargeElapsedPreparation() }
        reconcileUsage()
        if let run, run.isLive { record.limits.costSpent += run.costUSD }
        if record.state == .preparing { record.state = .notStarted }
        if task.isLive, task.status == .completed, let run, run.isLive, run.status == .completed,
           record.stopProof?.reaped == true, record.stopProof?.processGroupEmpty == true { record.state = .finished }
        if !writeFailed, task.isLive, record.state == .finished,
           record.canReplace || RuntimeHostNoToolReceiptReconciliation.reconciled(record, task: task) != nil
                || record.stopProof?.managedSSHOnly == true {
            do {
                let jobs = try RuntimeWorkspaceRemoteJobs.releaseEvidence(task: task, owner: record, context: context)
                if record.stopProof?.managedSSHOnly == true { record.pendingSSHJobSetDigest = jobs.identity ?? "unreadable" }
                else if !jobs.safe { record.pendingSSHJobSetDigest = jobs.identity }
            } catch {
                // Without the original identities, a later empty directory is
                // not proof that the remote work was withdrawn.
                record.pendingSSHJobSetDigest = "unreadable"
            }
        }
        if !writeFailed && record.canReplace {
            record.resourcesReleased = true
            record.providerSharedStateReleased = true
        }
        if record.state == .notStarted, record.cancellationRequested == true,
           !record.hasProviderLaunch, record.stopProof == nil,
           record.settlementInProgress == false, record.settlementLocalWorkStopped == true,
           record.settlementToolsStopped == true {
            try? save("This attempt was cancelled before the provider started. Your task history and files are preserved.", audit: true)
            return
        }
        let unresolved = record.resourcesReleased != true && record.providerProcess != nil
        let acceptsInstruction = task.isLive && RuntimeCompletedUserTurnContinuation.hasSettledTurn(record, task: task, context: context)
        let message = acceptsInstruction
            ? RuntimeExecutionOwnerNotice.endedWithReservation
            : "The provider exited, but ASTRA cannot confirm that its execution and tools stopped. Its resources remain reserved; new work and recovery must wait. The result, context and remaining limits are preserved."
        try? save(unresolved ? message : nil)
    }

    var isActive: Bool { lease != nil && !writeFailed }
    var persistedResourceRelease: Bool { !writeFailed && record.resourcesReleased == true }

    /// The kernel gate serializes live local preparation/execution. The
    /// protected journal separately quarantines uncertain prior effects.
    /// Closing the local gate never releases that journal's reservation.
    var providerLaunchGateCanRelease: Bool {
        guard !writeFailed, lease == nil, record.settlementInProgress == false,
              record.settlementLocalWorkStopped == true, record.settlementToolsStopped == true else {
            return persistedResourceRelease
        }
        if record.state == .notStarted, record.providerProcess == nil, record.stopProof == nil { return true }
        guard let proof = record.stopProof, proof.executionID == record.executionID,
              proof.process == record.providerProcess, proof.reaped, proof.processGroupEmpty else { return false }
        return proof.process.presence == .absent
    }

    func releaseProviderSharedState() -> Bool {
        let neverLaunched = record.state == .preparing && record.providerProcess == nil
            && !record.hasUnverifiedTools && record.settlementInProgress != true
            && record.settlementLocalWorkStopped != false
        guard isActive, record.canReplace || neverLaunched else { return false }
        record.providerSharedStateReleased = true
        do { try save(nil); return true } catch { return false }
    }

    func requestCancellation() {
        guard isActive, record.cancellationRequested != true else { return }
        record.cancellationRequested = true
        settlementScope?.cancel()
        try? save("Stopping the provider. ASTRA will keep its resources reserved until cleanup is confirmed.", audit: true)
    }

    var providerOwnershipReference: RuntimeProviderOwnershipReference {
        .init(journalRoot: Self.store(in: context).root.path, taskID: record.taskID, ownerID: record.ownerID, taskOwnerID: record.taskOwnerID)
    }

    func bindProviderSharedState(_ key: AgentRuntimeSharedStateKey) throws {
        guard isActive, record.cancellationRequested != true,
              record.providerSharedStateReleased == true || record.providerSharedStateKey == nil
                || record.providerSharedStateKey == key.rawValue else { throw RuntimeExecutionOwnerStore.Failure.busy }
        record.providerSharedStateKey = key.rawValue
        record.providerSharedStateReleased = false
        record.preparationStage = nil; record.preparationResource = nil
        try save(nil, audit: true)
    }

    /// The journal now holds this task's first receipt. Its ownership event makes the
    /// task tracked at once, so a lost receipt blocks it instead of reconciling again.
    private static func reportLegacyReconciliation(_ run: TaskRun, record: RuntimeExecutionOwnerRecord,
                                                   task: AgentTask, context: ModelContext) {
        guard task.isLive, task.modelContext === context else { return }
        context.insert(TaskEvent(task: task, eventType: TaskEventTypes.System.runtimeExecutionOwnership,
            payload: TaskEvent.payloadString(record, fallback: "{}")))
        AppLogger.audit(.workerLegacyExecutionReconciled, category: "Worker", taskID: task.id, fields: [
            "settled_run_id": run.id.uuidString,
            "settled_stop_reason": run.stopReason,
            "run_count": String(task.runs.count),
            "has_session_id": String(task.hasProviderSession),
            "runtime": record.runtime
        ])
        report("Earlier runs of this task finished under an older ASTRA version that kept no execution receipt. Each one ended, ran on this Mac, and belonged to an app session that has since exited, so ASTRA now tracks this task's execution.",
            task: task, context: context)
    }

    private static func replacementBlockedMessage(_ record: RuntimeExecutionOwnerRecord, inspection: RuntimeSessionInspection) -> String {
        if record.canBeginNewTurn && !record.canReplace {
            return "The provider turn finished, but ASTRA cannot verify that all relevant tools stopped. Recovery is blocked; the conversation and remaining limits are preserved."
        }
        return inspection.message
    }

    private func save(_ message: String?, audit: Bool = false) throws {
        guard let lease, !writeFailed else { throw RuntimeExecutionOwnerStore.Failure.writeFailed }
        record.updatedAt = Date()
        do { try lease.save(record) }
        catch {
            writeFailed = true
            Self.report("ASTRA could not update the recovery record. The existing attempt retains ownership; further launches are blocked until its state can be verified.", task: task, context: context)
            throw error
        }
        if task.isLive, task.modelContext === context, audit || message != nil {
            let payload = TaskEvent.payloadString(record, fallback: "{}")
            context.insert(TaskEvent(task: task, eventType: TaskEventTypes.System.runtimeExecutionOwnership, payload: payload, run: run))
            if let message { Self.report(message, task: task, context: context) }
            else { WorkspacePersistenceCoordinator.saveAndAutoExport(workspace: task.workspace, modelContext: context) }
        }
    }

    /// The payloads of one kind of event the task already has, oldest first.
    func savedPayloads(_ type: TaskEventType) -> [String] {
        guard task.isLive else { return [] }
        return TaskHistoryRead.events(for: task, ofTypes: [type.rawValue]).filter { $0.type == type.rawValue }
            .sorted { $0.timestamp < $1.timestamp }.map(\.payload)
    }

    /// Looks for containers this preparation left unconfirmed until Docker answers.
    func confirmPreparationLater(_ cleanup: WorkspaceContainerCleanup) {
        guard record.preparationContainers != nil else { return }
        WorkspaceContainerPreparationRecovery.start(in: context, cleanup: cleanup)
    }

    /// Why this run's container must not be made: it would hold a credential
    /// for a project the person did not say yes to. Nil lets it be made.
    func containerCredentialRefusal(for environment: WorkspaceExecutionEnvironment) -> String? {
        // A task that is gone has nobody who said yes.
        guard task.isLive else {
            return ContainerCredentialLaunchGate.refusal(environment: environment, taskID: nil, checkout: "", modelContext: nil)
        }
        return ContainerCredentialLaunchGate.refusal(
            environment: environment, taskID: task.id, checkout: containerCheckout, modelContext: context
        )
    }

    /// A folder that would let this run's container write the person's answers.
    func writableAnswersFolder(in environment: WorkspaceExecutionEnvironment) -> String? {
        ContainerCredentialLaunchGate.writableAnswersFolder(in: environment, modelContext: context)
    }

    /// Why nothing may run in this container now, for either reason above.
    func containerRefusal(for environment: WorkspaceExecutionEnvironment) -> String? {
        writableAnswersFolder(in: environment).map(ContainerCredentialLaunchGate.answersFolderRefusal)
            ?? containerCredentialRefusal(for: environment)
    }

    /// The run records what its container was really made from and the Docker
    /// it is in, so that a later check finds that container and no other.
    func recordContainer(_ container: RuntimeRunContainer, environment: WorkspaceExecutionEnvironment) {
        guard isActive, let run, run.isLive else { return }
        run.executionEnvironmentSnapshotJSON = ExecutionEnvironmentStore.encodeSnapshot(environment)
        record.runContainer = container
        try? save(nil)
    }

    private var containerCheckout: String { launchCheckout ?? TaskWorkspaceAccess(task: task).codeWorkingDirectory }

    /// Decides, once for this launch, whether the project's own setup and
    /// start commands run beside the credential in its container. The agent
    /// is told this answer and the container is made with it.
    func decideContainerProjectCommands(for environment: WorkspaceExecutionEnvironment) -> Bool {
        let decision = projectCommandsAreAllowed(for: environment)
        projectCommandDecision = decision
        return decision
    }

    /// What was decided for this launch; worked out now when nothing was.
    func runsContainerProjectCommands(for environment: WorkspaceExecutionEnvironment) -> Bool {
        task.isLive && (projectCommandDecision ?? projectCommandsAreAllowed(for: environment))
    }

    private func projectCommandsAreAllowed(for environment: WorkspaceExecutionEnvironment) -> Bool {
        task.isLive && ContainerCredentialLaunchGate.runsProjectCommands(
            environment: environment, checkout: containerCheckout, modelContext: context
        )
    }

    /// Keeps an event with the task itself. A launch works on a copy of the
    /// task, and an event given to that copy is lost with it.
    func insertEvent(_ type: TaskEventType, payload: some Encodable) {
        guard task.isLive, task.modelContext === context else { return }
        context.insert(TaskEvent.structuredPayloadEvent(task: task, eventType: type, payload: payload, run: run))
        WorkspacePersistenceCoordinator.saveWithoutAutoExport(modelContext: context)
    }

    static func report(_ message: String, task: AgentTask, context: ModelContext, pause: Bool = false, autoExport: Bool = true) {
        guard task.isLive, task.modelContext === context else { return }
        if pause { TaskStateMachine.pauseForRuntimeReview(task, modelContext: context) }
        context.insert(TaskEvent(task: task, eventType: TaskEventTypes.System.info, payload: message))
        if autoExport { WorkspacePersistenceCoordinator.saveAndAutoExport(workspace: task.workspace, modelContext: context) }
        else { WorkspacePersistenceCoordinator.saveWithoutAutoExport(modelContext: context) }
    }

    /// `RuntimeSessionInspection` reads whether an execution is owned here, so
    /// a change to this set is announced like a journal write.
    private static func setActive(_ key: String, _ isActive: Bool, taskID: UUID) {
        let changed = isActive ? active.insert(key).inserted : active.remove(key) != nil
        if changed { RuntimeExecutionOwnerJournalChange.post(taskID: taskID) }
    }

    private static func key(taskID: UUID, context: ModelContext) -> String { store(in: context).root.path + "/" + taskID.uuidString }
}
