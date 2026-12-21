import Foundation
import SwiftData
import ASTRACore
import ASTRAModels
import ASTRAPersistence

/// Why a reservation ended, saved with the release. It is evidence for a
/// person reading the journal; nothing reads the basis back to decide anything.
///
/// `decision` is written by `RuntimeReservationRelease.release(_:decidedFor:)`
/// when a person starts past a holder in "Review workspace". The basis was
/// declared one build before anything wrote it, because an unknown basis
/// fails to decode and one unreadable receipt stops every admission. A new
/// basis needs the same head start.
struct RuntimeReservationReleaseRecord: Codable, Equatable, Sendable {
    enum Basis: String, Codable, Sendable {
        /// The exit record already showed nothing was left.
        case exitProof = "exit_proof"
        /// The process table, asked after the exit, showed nothing from the launch alive.
        case processTable = "process_table"
        /// Every execution of the owner ended before this Mac's current boot.
        case hostRestart = "host_restart"
        /// A person let another request start past what the rule could not answer.
        case decision
    }
    let basis: Basis
    var bootedAt: Date? = nil
    /// With `decision`: the request the person let start, and what the
    /// dialog named when they did. No time is kept here, so that saving the
    /// same decision again after an interruption writes the same record.
    var requestID: UUID? = nil
    var named: [String]? = nil
}

/// A reservation keeps two live writers out of one folder. It ends when
/// nothing its owner started can still act, and that is a question about
/// now: the process table, this boot, the SSH job inventory. The outcome of
/// the work is not part of the answer, because a process that failed is as
/// gone as one that succeeded.
///
/// A workspace that offers an SSH route does not keep a reservation by
/// itself. The reservation protects a folder on this Mac, which only a
/// process on this Mac can change, and the local facts cover that: a local
/// `ssh` still running is a survivor like any other. What stays held is an
/// SSH job ASTRA tracks that has not ended.
///
/// This is the one place that decides a saved reservation has ended
/// (`RuntimeExecutionOwner.finish()` asks the same question at exit through
/// `canReplace`). That includes a person's decision to start past what the
/// rule cannot answer (`release(_:decidedFor:)`), which ends a reservation
/// the same way and records who decided instead of which fact answered.
/// Retry and recovery do not read it: they keep `canReplace`, which a
/// release granted here does not change.
///
/// Design: docs/specs/2026-11-18-workspace-reservation-and-parallelism.md, A and B.
@MainActor
enum RuntimeReservationRelease {
    /// One fact that keeps a reservation. `isRunning` facts are observed on
    /// this Mac now; every other fact is something ASTRA cannot observe.
    enum Blocker: Equatable, Sendable {
        case taskWorking
        case providerAlive(pid: Int32)
        case survivors([RuntimeLocalSurvivorObservation.Survivor])
        case settling
        /// SSH jobs of the owner that have not ended, by job ID.
        case sshJobs([String])
        /// The owner's job records cannot be read, or they are not the jobs
        /// its receipt recorded at exit.
        case sshJobsUnreadable
        case container
        case placementUnrecorded
        /// No exit record or scope value to ask about, and no restart since.
        case lostRun
        case processTableUnreadable
        case settlementUnconfirmed
        case sessionUnverified
        case lineageUnreadable
        /// The holder is still at work, so the rest is not known yet: a
        /// worker holds the task's lease, or the provider still runs and has
        /// left no exit record to ask. It comes only with `taskWorking` or
        /// `providerAlive`.
        case unasked

        var isRunning: Bool {
            switch self {
            case .taskWorking, .providerAlive, .survivors, .settling: true
            default: false
            }
        }

        /// The holder is itself still at work. A person cannot start past
        /// that. A process a finished holder left behind (`survivors`) they
        /// can, once it has been named to them.
        var holderIsActive: Bool {
            switch self {
            case .taskWorking, .providerAlive, .settling: true
            default: false
            }
        }

        /// What a decision record says the person was told.
        var auditNames: [String] {
            switch self {
            case .taskWorking: ["task_working"]
            case .providerAlive(let pid): ["provider:\(pid)"]
            case .survivors(let found): found.map { "process:\($0.name):\($0.process.pid)" }
            case .settling: ["settling"]
            case .sshJobs(let ids): ids.map { "ssh_job:\($0)" }
            case .sshJobsUnreadable: ["ssh_jobs_unreadable"]
            case .container: ["container"]
            case .placementUnrecorded: ["placement_unrecorded"]
            case .lostRun: ["lost_run"]
            case .processTableUnreadable: ["process_table_unreadable"]
            case .settlementUnconfirmed: ["settlement_unconfirmed"]
            case .sessionUnverified: ["session_unverified"]
            case .lineageUnreadable: ["lineage_unreadable"]
            case .unasked: ["unasked"]
            }
        }
    }

    enum Verdict: Equatable, Sendable {
        case release(RuntimeReservationReleaseRecord.Basis)
        case held([Blocker])
    }

    /// The stop proof, when it is the one written for this execution's process.
    nonisolated private static func proof(of execution: RuntimeExecutionOwnerRecord) -> RuntimeExecutionStopProof? {
        guard let proof = execution.stopProof, proof.executionID == execution.executionID,
              proof.process == execution.providerProcess else { return nil }
        return proof
    }

    /// An attempt that never reached a provider launch. An older receipt has
    /// no launch count, so there only an attempt that never bound a run counts.
    nonisolated private static func neverLaunched(_ execution: RuntimeExecutionOwnerRecord) -> Bool {
        (execution.state == .notStarted || execution.state == .preparing)
            && execution.providerProcess == nil && execution.stopProof == nil
            && (execution.providerLaunchCount == 0 || execution.runID == nil)
    }

    /// True when the receipt alone already holds the reservation, so no task
    /// fetch, journal, lineage or process-table read can change the answer.
    /// Every held receipt is asked this on every ownership refresh.
    nonisolated static func heldByReceiptAlone(_ saved: RuntimeExecutionOwnerRecord) -> Bool {
        if saved.sessionVerificationPending == true { return true }
        if let process = saved.providerProcess, process.presence == .present { return true }
        return false
    }

    /// The exact jobs a receipt recorded at exit were withdrawn before any
    /// of them started. Retry's stop-proof upgrade needs this; the
    /// reservation only needs them ended.
    private static func sshJobsWithdrawn(_ saved: RuntimeExecutionOwnerRecord, task: AgentTask, context: ModelContext) -> Bool {
        guard let expected = saved.pendingSSHJobSetDigest,
              let evidence = try? RuntimeWorkspaceRemoteJobs.releaseEvidence(task: task, owner: saved, context: context) else { return false }
        return evidence.safe && evidence.identity == expected
    }

    /// The whole rule, for the receipt and every execution retained in its
    /// lineage. `journal` is the receipt's own file: its change time is the
    /// kernel's statement of when the receipt was last written. Every launch
    /// it asks the process table about is answered from one read of the
    /// table, unless the caller passes its own `observe`.
    ///
    /// `whole` is for a person's decision. The rule stops at the first
    /// execution that holds the reservation, because nothing earlier can end
    /// it. A person is shown, and decides past, everything there is: every
    /// retained execution and every SSH job is asked, and the process table
    /// is read again even where a recorded survivor already answers.
    static func verdict(_ saved: RuntimeExecutionOwnerRecord, task: AgentTask, journal: URL,
                        store: RuntimeExecutionOwnerStore, context: ModelContext, bootedAt: Date?,
                        whole: Bool = false,
                        observe: (RuntimeLocalSurvivorObservation.Launch) -> RuntimeLocalSurvivorObservation
                            = RuntimeProcessTableReading().observe) -> Verdict {
        var blockers: [Blocker] = []
        func hold(_ blocker: Blocker) { if !blockers.contains(blocker) { blockers.append(blocker) } }
        if task.runs.contains(where: { $0.status == .running }) { hold(.taskWorking) }
        if saved.sessionVerificationPending == true { hold(.sessionUnverified) }
        let journalPredatesBoot = bootedAt.map { ProviderSharedStateReadObservation.journalPredatesBoot(journal, bootedAt: $0) } ?? false
        let runs = Dictionary(grouping: task.runs, by: \.id)
        var askedProcessTable = false
        var answeredByRestart = false
        var asked: Set<String> = []

        // Set when an execution's receipt recorded SSH jobs at its exit.
        var recordedSSHJobs = false
        // Earlier executions that recorded their own job set at exit.
        var retainedJobSets: [(RuntimeExecutionOwnerRecord, String)] = []

        func ask(_ execution: RuntimeExecutionOwnerRecord) {
            asked.insert(execution.executionID.uuidString)
            let proof = proof(of: execution)
            let supervisorGone = execution.appProcess.presence == .absent
            let ended = proof?.capturedAt ?? execution.updatedAt
            // Nothing on this Mac outlives a restart: the receipt, its exit
            // and the ASTRA process that supervised it all predate this boot.
            let beforeBoot = journalPredatesBoot && supervisorGone && (bootedAt.map { ended < $0 } ?? false)

            if execution.settlementInProgress == true || execution.settlementLocalWorkStopped == false
                || execution.settlementToolsStopped == false {
                if beforeBoot { answeredByRestart = true }
                else { hold(execution.settlementInProgress == true && !supervisorGone ? .settling : .settlementUnconfirmed) }
            }
            if let digest = execution.pendingSSHJobSetDigest {
                recordedSSHJobs = true
                if execution.executionID != saved.executionID { retainedJobSets.append((execution, digest)) }
            }
            // A preparation's setup may still run in a container, which Docker
            // is asked about (`WorkspaceContainerPreparationRecovery`).
            if execution.preparationContainers != nil { if beforeBoot { answeredByRestart = true } else { hold(.container) } }
            guard !neverLaunched(execution) else { return }

            // Where it ran. A container keeps its own process table, so Docker
            // answers for it at the exit. ASTRA starts every container on this
            // Mac and without a restart policy, so none outlives a restart.
            if let id = execution.runID, let matches = runs[id], matches.count == 1, let run = matches.first,
               run.runtimeID == execution.runtime, let json = run.executionEnvironmentSnapshotJSON,
               let environment = try? JSONDecoder().decode(WorkspaceExecutionEnvironment.self, from: Data(json.utf8)) {
                if !environment.isHost, !beforeBoot, proof?.container?.endedAt == nil { hold(.container) }
            } else { hold(.placementUnrecorded) }

            if let process = execution.providerProcess {
                switch process.presence {
                // Its exit, and whatever it leaves, cannot be asked until it ends.
                case .present: hold(.providerAlive(pid: process.pid)); hold(.unasked); return
                case .unknown: if !beforeBoot { hold(.lostRun); return }
                case .absent: break
                }
            }
            guard let proof else {
                // No exit record: the attempt was labelled not started after a
                // provider did launch, or ASTRA lost the run. Whatever it started
                // on this Mac ran before the boot, or there is nothing to ask the
                // process table about.
                if beforeBoot { answeredByRestart = true } else { hold(.lostRun) }
                return
            }
            if beforeBoot { answeredByRestart = true; return }
            guard proof.reaped, proof.processGroupEmpty else { hold(.lostRun); return }
            // The transcript shows no tool ran.
            if proof.toolsStopped { return }
            // The only tool was ASTRA's SSH helper, which starts nothing here
            // that outlives the launch; its jobs are asked about below. Where
            // the exit also asked the process table, that answer is still read.
            guard let earlier = proof.localSurvivors else {
                if proof.managedSSHOnly != true { hold(.lostRun) }
                return
            }
            // A recorded survivor that is still there answers the rule without a scan.
            let alive = earlier.survivors.filter { $0.process.presence != .absent }
            // In one order, so that the same processes read as the same answer.
            func ordered(_ found: [RuntimeLocalSurvivorObservation.Survivor]) -> [RuntimeLocalSurvivorObservation.Survivor] {
                found.sorted { $0.process.pid < $1.process.pid }
            }
            if !alive.isEmpty, !whole { hold(.survivors(ordered(alive))); return }
            let now = observe(earlier.launch)
            // What a survivor started since is named with it. A table that
            // cannot be read keeps the survivors already known.
            let found = alive + now.survivors.filter { seen in !alive.contains { $0.process == seen.process } }
            if !now.complete {
                hold(.processTableUnreadable)
                if !alive.isEmpty { hold(.survivors(ordered(alive))) }
            } else if !found.isEmpty { hold(.survivors(ordered(found))) }
            else { askedProcessTable = true }
        }

        ask(saved)
        // When the receipt's own facts hold it, no earlier execution can end it.
        guard blockers.isEmpty || whole else { return .held(blockers) }
        if let retained = try? store.retainedExecutions(of: saved) {
            // A release is final, for the execution and for everything it
            // retained: every path that ends a reservation answered that
            // lineage then, or required it to carry no uncertainty. Asking
            // what lies behind a released execution again judged it against
            // the newer receipt's journal time, so runs a restart had already
            // answered read as lost the moment a new turn retained the head,
            // even a turn that launched nothing. The walk stops there.
            for execution in retained {
                if execution.resourcesReleased == true { break }
                ask(execution)
            }
        } else {
            hold(.lineageUnreadable)
            if !whole { return .held(blockers) }
        }
        // A tracked SSH job that has not ended keeps the reservation. So does a
        // job record that cannot be read. Where a receipt recorded its jobs at
        // exit, the set found now must be that set: a missing or replaced
        // record is not an ended job.
        if recordedSSHJobs || !ProviderSharedStateReadObservation.noRemoteRegistrations(for: saved.taskID, store: store) {
            // One read of the job records answers both what is open and whether it is the recorded set.
            let read = try? RuntimeWorkspaceRemoteJobs.releaseInventory(task: task, owner: saved, context: context)
            let jobs = read?.jobs
            let found: Bool
            if let expected = saved.pendingSSHJobSetDigest {
                found = read?.identity == expected
            } else { found = !recordedSSHJobs || jobs?.isEmpty == false }
            if let jobs, found {
                let open = jobs.filter { !$0.status.isTerminal && asked.contains($0.executionID) }.map(\.jobID)
                if !open.isEmpty { hold(.sshJobs(open.sorted())) }
            } else { hold(.sshJobsUnreadable) }
            // An earlier execution's set is checked as that execution saw it:
            // a record of it that went missing is not an ended job, even when
            // another of the lineage's jobs can still be found.
            if !retainedJobSets.isEmpty {
                let identities = try? RuntimeWorkspaceRemoteJobs.lineageIdentities(task: task, owner: saved, context: context)
                for (execution, expected) in retainedJobSets where identities?[execution.executionID] != expected {
                    hold(.sshJobsUnreadable)
                }
            }
        }
        guard blockers.isEmpty else { return .held(blockers) }
        return .release(answeredByRestart ? .hostRestart : askedProcessTable ? .processTable : .exitProof)
    }

    /// The one task row a saved reservation belongs to.
    static func owner(of record: RuntimeExecutionOwnerRecord, context: ModelContext) throws -> AgentTask? {
        let taskID = record.taskID
        let tasks = try context.fetch(FetchDescriptor<AgentTask>(predicate: #Predicate { $0.id == taskID }))
        if let owner = record.taskOwnerID { return tasks.first { $0.persistentModelID == owner } }
        // A receipt from before owners were recorded. One row is its task.
        // Among copies, it is the one whose history recorded this execution.
        guard tasks.count > 1 else { return tasks.first }
        guard let owner = try? RuntimeTaskOwnerJournal.legacyOwner(record, context: context) else { return nil }
        return tasks.first { $0.persistentModelID == owner }
    }

    /// Throws `busy` while a worker of that task holds it. Copies of one
    /// task share one lock file, so a second copy is read and written
    /// `under` the lease the first already holds.
    private static func lease(for record: RuntimeExecutionOwnerRecord, store: RuntimeExecutionOwnerStore,
                              under held: RuntimeExecutionOwnerStore.Lease? = nil) throws -> RuntimeExecutionOwnerStore.Lease {
        let legacy = try store.read(taskID: record.taskID) == record
        let scope = legacy ? nil : record.taskOwnerID
        if let held { return try held.sibling(taskOwnerID: scope, in: store) }
        return try store.acquire(taskID: record.taskID, taskOwnerID: scope)
    }

    /// What keeps one saved reservation now, for a person to read: the
    /// rule's answer under the task lease. A lease held elsewhere is a
    /// worker still at work, and the rest is not asked: copies of one task
    /// share the lease, so a finished copy beside a working one answers the
    /// same. Empty when the rule would end the reservation.
    static func standing(_ record: RuntimeExecutionOwnerRecord, task: AgentTask, store: RuntimeExecutionOwnerStore,
                         context: ModelContext, bootedAt: Date? = ProviderSharedStateReadObservation.hostBootTime(),
                         observe: (RuntimeLocalSurvivorObservation.Launch) -> RuntimeLocalSurvivorObservation
                             = RuntimeProcessTableReading().observe) throws -> [Blocker] {
        let lease: RuntimeExecutionOwnerStore.Lease
        do { lease = try self.lease(for: record, store: store) }
        catch RuntimeExecutionOwnerStore.Failure.busy { return [.taskWorking, .unasked] }
        defer { withExtendedLifetime(lease) {} }
        guard try lease.read() == record else { throw RuntimeExecutionOwnerStore.Failure.busy }
        guard case .held(let blockers) = verdict(record, task: task, journal: lease.recordURL, store: store,
            context: context, bootedAt: bootedAt, whole: true, observe: observe) else { return [] }
        return blockers
    }

    /// A reservation as a person reviewed it: the receipt shown, and what
    /// the rule answered for it then.
    struct Reviewed: Equatable {
        let receipt: RuntimeExecutionOwnerRecord
        let blockers: [Blocker]
        /// The open SSH jobs `blockers` names, each with the launch it is.
        var jobs: [ReviewedWorkspaceSSHJob] = []
    }

    /// The open SSH jobs an answer names, with the launch each one is. An
    /// answer keeps only job IDs, and a job started again under the same ID
    /// is not the job a person was shown.
    static func openJobs(_ blockers: [Blocker], of record: RuntimeExecutionOwnerRecord, task: AgentTask,
                         context: ModelContext) throws -> [ReviewedWorkspaceSSHJob] {
        let ids = Set(blockers.flatMap { blocker -> [String] in if case .sshJobs(let ids) = blocker { ids } else { [] } })
        guard !ids.isEmpty else { return [] }
        return try RuntimeWorkspaceRemoteJobs.inventory(task: task, owner: record, context: context)
            .filter { ids.contains($0.jobID) }.sorted { ($0.executionID, $0.jobID) < ($1.executionID, $1.jobID) }
    }

    /// A person's decision ends the reservations they reviewed, past what
    /// the rule cannot observe and past a process a finished holder left
    /// behind. Every holder is asked again under its lease and must answer
    /// exactly as it did in the dialog; one that is itself at work is never
    /// released, and nothing is written unless all of them pass. The stop
    /// proof stays as written at exit, so Retry in a holder stays refused.
    /// The caller holds the admission fence.
    static func release(_ reviewed: [Reviewed], decidedFor requestID: UUID, store: RuntimeExecutionOwnerStore,
                        context: ModelContext, bootedAt: Date? = ProviderSharedStateReadObservation.hostBootTime(),
                        observe: (RuntimeLocalSurvivorObservation.Launch) -> RuntimeLocalSurvivorObservation
                            = RuntimeProcessTableReading().observe) throws {
        var holders: [(saved: RuntimeExecutionOwnerRecord, task: AgentTask, lease: RuntimeExecutionOwnerStore.Lease, named: [String])] = []
        for item in reviewed {
            guard let task = try owner(of: item.receipt, context: context) else { throw RuntimeExecutionOwnerStore.Failure.unreadable }
            let lease = try self.lease(for: item.receipt, store: store,
                under: holders.first(where: { $0.saved.taskID == item.receipt.taskID })?.lease)
            guard try lease.read() == item.receipt, !item.blockers.isEmpty,
                  !item.blockers.contains(where: \.holderIsActive),
                  verdict(item.receipt, task: task, journal: lease.recordURL, store: store, context: context,
                      bootedAt: bootedAt, whole: true, observe: observe) == .held(item.blockers),
                  try openJobs(item.blockers, of: item.receipt, task: task, context: context) == item.jobs
            else { throw RuntimeExecutionOwnerStore.Failure.busy }
            holders.append((item.receipt, task, lease, item.blockers.flatMap(\.auditNames)))
        }
        for holder in holders {
            var released = holder.saved
            released.resourcesReleased = true
            released.providerSharedStateReleased = true
            released.reservationRelease = .init(basis: .decision, requestID: requestID, named: Array(holder.named.prefix(64)))
            released.updatedAt = Date()
            released = try holder.lease.saveReconciliation(from: holder.saved, to: released)
            context.insert(TaskEvent(task: holder.task, eventType: TaskEventTypes.System.runtimeExecutionOwnership,
                payload: TaskEvent.payloadString(released, fallback: "{}"),
                run: holder.task.runs.first { $0.id == released.runID }))
            try WorkspacePersistenceCoordinator.saveWithoutAutoExportOrThrow(workspace: holder.task.workspace,
                modelContext: context, taskID: holder.task.id,
                auditFields: ["operation": "release_by_decision", "basis": RuntimeReservationReleaseRecord.Basis.decision.rawValue,
                              "request_id": requestID.uuidString])
        }
    }

    /// Docker confirmed that every container of an interrupted preparation is
    /// stopped. A receipt with nothing else open is settled as it would have
    /// been when its run ended; the ordinary rules read any other. A deleted
    /// task's receipt holds the checkout too, and only has no row to tell.
    /// `stopped` asks Docker under the task's lease, which a preparation at
    /// work holds in whichever copy of ASTRA runs it. False keeps the hold.
    static func endPreparation(of record: RuntimeExecutionOwnerRecord, store: RuntimeExecutionOwnerStore, context: ModelContext,
                               stopped: () async -> Bool) async throws -> Bool {
        guard record.preparationContainers != nil else { return true }
        let task = try owner(of: record, context: context)
        let lease = try lease(for: record, store: store)
        defer { withExtendedLifetime(lease) {} }
        guard try lease.read() == record else { throw RuntimeExecutionOwnerStore.Failure.busy }
        guard await stopped(), try lease.read() == record else { return false }
        var ended = record
        ended.preparationContainers = nil
        if ended.canReplace {
            ended.resourcesReleased = true
            ended.providerSharedStateReleased = true
        }
        ended.updatedAt = Date()
        try lease.save(ended)
        guard let task else { return true }
        context.insert(TaskEvent(task: task, eventType: TaskEventTypes.System.runtimeExecutionOwnership,
            payload: TaskEvent.payloadString(ended, fallback: "{}"), run: task.runs.first { $0.id == ended.runID }))
        try WorkspacePersistenceCoordinator.saveWithoutAutoExportOrThrow(workspace: task.workspace, modelContext: context,
            taskID: task.id, auditFields: ["operation": "confirm_preparation_containers_stopped"])
        return true
    }

    /// Asks the rule for every saved reservation and releases those that
    /// pass. It holds the admission fence and the task lease; a live worker,
    /// a changed receipt and an unreadable one are skipped and asked again on
    /// the next refresh. No task, request, run, usage or output is rewritten.
    /// Returns how many reservations it ended.
    @discardableResult
    static func reconcile(in store: RuntimeExecutionOwnerStore, context: ModelContext,
                          bootedAt: Date? = ProviderSharedStateReadObservation.hostBootTime(),
                          observe: (RuntimeLocalSurvivorObservation.Launch) -> RuntimeLocalSurvivorObservation
                              = RuntimeProcessTableReading().observe) throws -> Int {
        let candidates = try store.records().filter {
            RuntimeResourceOwnership.retainsResources($0) && $0.resourceClaims != nil && !heldByReceiptAlone($0)
        }
        guard !candidates.isEmpty else { return 0 }
        let admission: RuntimeExecutionOwnerStore.Lease
        do { admission = try store.acquireAdmission() }
        catch RuntimeExecutionOwnerStore.Failure.busy { return 0 }
        defer { withExtendedLifetime(admission) {} }
        var ended = 0
        for candidate in candidates {
            let lease: RuntimeExecutionOwnerStore.Lease
            do { lease = try self.lease(for: candidate, store: store) }
            catch RuntimeExecutionOwnerStore.Failure.busy { continue }
            defer { withExtendedLifetime(lease) {} }
            guard let task = try owner(of: candidate, context: context), let saved = try lease.read(), saved == candidate else { continue }
            // One process-table answer per launch per pass, shared with the proof upgrade below.
            var observations: [String: RuntimeLocalSurvivorObservation] = [:]
            func observeOnce(_ launch: RuntimeLocalSurvivorObservation.Launch) -> RuntimeLocalSurvivorObservation {
                if let known = observations[launch.scope] { return known }
                let value = observe(launch)
                observations[launch.scope] = value
                return value
            }
            guard case .release(let basis) = verdict(saved, task: task, journal: lease.recordURL, store: store,
                context: context, bootedAt: bootedAt, observe: observeOnce) else { continue }
            var released = saved
            released.preparationContainers = nil // the rule only passes when none can run
            // Jobs that ended end the reservation. Only the exact recorded jobs,
            // withdrawn before any started, also settle the saved inventory,
            // which is what Retry's stop-proof upgrade below asks for.
            let settledSSHInventory = sshJobsWithdrawn(saved, task: task, context: context)
            if settledSSHInventory { released.pendingSSHJobSetDigest = nil }
            // Where today's rules also upgrade the stop proof they still do,
            // under their own unchanged conditions: Retry reads that upgrade.
            var operation = settledSSHInventory ? "release_after_ssh_cancellation" : "release_reservation"
            if !settledSSHInventory, let restarted = try RuntimeHostRestartRelease.released(
                released, task: task, journal: lease.recordURL, store: store, bootedAt: bootedAt) {
                released = restarted; operation = "release_after_host_restart"
            } else if RuntimeHostNoToolReceiptReconciliation.awaitsLocalSurvivors(saved),
                      let reobserved = RuntimeHostNoToolReceiptReconciliation.reobserved(released, observe: observeOnce) {
                released = reobserved; operation = "release_after_local_survivors_exited"
            } else if let reconciled = RuntimeHostNoToolReceiptReconciliation.reconciled(
                released, task: task, managedSSHJobsVerified: settledSSHInventory) {
                released = reconciled
                if !settledSSHInventory { operation = "reconcile_finished_host_no_tool_receipt" }
            }
            released.resourcesReleased = true
            released.providerSharedStateReleased = true
            released.reservationRelease = .init(basis: basis, bootedAt: basis == .hostRestart ? bootedAt : nil)
            released.updatedAt = Date()
            // The journal keeps the original receipt's digest even if the audit save is interrupted.
            released = try lease.saveReconciliation(from: saved, to: released)
            context.insert(TaskEvent(task: task, eventType: TaskEventTypes.System.runtimeExecutionOwnership,
                payload: TaskEvent.payloadString(released, fallback: "{}"),
                run: task.runs.first { $0.id == released.runID }))
            try WorkspacePersistenceCoordinator.saveWithoutAutoExportOrThrow(workspace: task.workspace,
                modelContext: context, taskID: task.id,
                auditFields: ["operation": operation, "basis": basis.rawValue])
            ended += 1
        }
        return ended
    }
}
