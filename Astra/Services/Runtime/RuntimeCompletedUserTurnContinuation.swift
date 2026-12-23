import Foundation
import SwiftData
import ASTRACore
import ASTRAModels

/// Admission after a settled turn for a newly authored human instruction within the SAME logical
/// owner. This never certifies tool cleanup, releases a reservation, or permits
/// automatic replay. Uncertain earlier effects remain owned and recorded.
@MainActor
enum RuntimeCompletedUserTurnContinuation {
    static func permits(_ saved: RuntimeExecutionOwnerRecord, task: AgentTask,
                        request: TaskTurnRequest?, context: ModelContext) -> Bool {
        guard saved.sessionVerificationPending != true, task.isLive, task.modelContext === context,
              let request, request.modelContext === context, request.state.isActive,
              request.taskID == task.id else { return false }
        if RuntimeExecutionAdmission.resolve(request: request, task: task) == .userInstruction,
           hasSettledTurn(saved, task: task, context: context) || hasEndedReservation(saved, task: task, context: context) { return true }
        guard hasUnlaunchedPreparation(saved, task: task, context: context),
              request.kind == .followUp,
              let source = TaskHistoryRead.event(id: request.sourceEventID, in: task),
              source.type == TaskEventTypes.Conversation.userMessage.rawValue else { return false }
        if saved.continuingUserRequestID == request.id {
            // A source linked during preflight is not consumed by a provider
            // when the durable launch-intent boundary was never crossed.
            return (source.run == nil || source.run?.id == saved.runID)
                && (request.runID == nil || request.runID == saved.runID)
                && (request.startedAt == nil || (saved.runID != nil && request.runID == saved.runID))
        }
        // A different message must not silently supersede accepted unsent work.
        guard let previousID = saved.continuingUserRequestID,
              let previous = try? TaskTurnRequestRepository.request(id: previousID, in: context),
              !previous.state.isActive else { return false }
        return RuntimeExecutionAdmission.resolve(request: request, task: task) == .userInstruction
    }

    static func hasCompletedTurn(_ saved: RuntimeExecutionOwnerRecord, task: AgentTask,
                                 context: ModelContext) -> Bool {
        settledBasis(saved, task: task, context: context, excluding: [], requiresSuccess: true, journal: nil)
    }

    /// Failure ends the provider turn without certifying completion of the
    /// user's work. A new human message can continue the same reserved owner
    /// once local execution and settlement have ended. Automatic recovery and
    /// other tasks still need their original, stronger cleanup proof.
    ///
    /// - Parameter journal: The store on disk when nil. A view passes a
    ///   `RuntimeExecutionOwnerJournalSnapshot` read off the main actor.
    static func hasSettledTurn(_ saved: RuntimeExecutionOwnerRecord, task: AgentTask,
                               context: ModelContext, journal: (any RuntimeExecutionOwnerJournalSource)? = nil) -> Bool {
        settledBasis(saved, task: task, context: context, excluding: [], requiresSuccess: false, journal: journal)
    }

    /// What a person's workspace decision in ANOTHER task accepts of the task
    /// holding the workspace: its latest turn is over, whether or not it
    /// succeeded. A failed, timed-out or over-budget turn leaves the same
    /// local evidence as a completed one, and without this the holder kept
    /// its workspace from every other task for good. Nothing about the
    /// process is relaxed: the original stop proof must show an empty group
    /// (a later look at a timed-out group serves only the owner's own next
    /// message), and a turn that was cancelled stays fenced. Tool effects
    /// remain unverified; accepting that is the person's decision.
    static func hasEndedTurn(_ saved: RuntimeExecutionOwnerRecord, task: AgentTask,
                             context: ModelContext) -> Bool {
        saved.cancellationRequested != true && saved.stopProof?.processGroupEmpty == true
            && settledBasis(saved, task: task, context: context, excluding: [], requiresSuccess: false, journal: nil)
    }

    /// `RuntimeReservationRelease` ended this owner's reservation: nothing it
    /// started can still act, whatever its last turn left behind (a stale
    /// settlement barrier, a timed-out process group, a cancellation). A new
    /// human message may then continue the task. It is not a replay: Retry
    /// and recovery still need `canReplace`.
    static func hasEndedReservation(_ saved: RuntimeExecutionOwnerRecord, task: AgentTask,
                                    context: ModelContext) -> Bool {
        saved.resourcesReleased == true && saved.reservationRelease != nil
            && saved.taskID == task.id && saved.taskOwnerID == task.persistentModelID
            && !task.runs.contains(where: { $0.status == .running })
            && (try? RuntimeExecutionOwner.store(in: context).retainedExecutions(of: saved)) != nil
    }

    /// - Parameter journal: As for `hasSettledTurn`.
    static func hasUnlaunchedPreparation(_ saved: RuntimeExecutionOwnerRecord, task: AgentTask,
                                        context: ModelContext, journal: (any RuntimeExecutionOwnerJournalSource)? = nil) -> Bool {
        guard unlaunched(saved, task: task, context: context),
              let history = try? (journal ?? RuntimeExecutionOwner.store(in: context)).retainedReceipts(of: saved),
              let settledIndex = history.firstIndex(where: { settledState($0) }) else { return false }
        let preparations = [saved] + Array(history.prefix(settledIndex))
        guard preparations.allSatisfy({ unlaunched($0, task: task, context: context) }) else { return false }
        let ignored = Set(preparations.compactMap(\.runID))
        return settledBasis(history[settledIndex], task: task, context: context, excluding: ignored,
                            requiresSuccess: false, journal: journal)
    }

    /// The retained receipt whose settlement `hasUnlaunchedPreparation` asks
    /// the journal about, beyond `saved`'s own history: the newest settled
    /// one, when `saved` is in a state an unlaunched preparation can be in.
    /// Reads only receipt states, so `RuntimeExecutionOwnerJournalSnapshot`
    /// reads that history ahead of time, off the main actor.
    nonisolated static func settledPredecessor(of saved: RuntimeExecutionOwnerRecord,
                                               in history: [RuntimeExecutionOwnerRecord]) -> RuntimeExecutionOwnerRecord? {
        guard preparationState(saved) else { return nil }
        return history.first(where: { settledState($0) })
    }

    nonisolated private static func preparationState(_ saved: RuntimeExecutionOwnerRecord) -> Bool {
        saved.state == .preparing || saved.state == .notStarted
    }

    nonisolated private static func settledState(_ saved: RuntimeExecutionOwnerRecord) -> Bool {
        // Settlement may have committed before finish() persisted .finished.
        // All run, barrier and process evidence is checked separately below.
        saved.state == .finished || saved.state == .stopped || saved.state == .unverified
    }

    private static func unlaunched(_ saved: RuntimeExecutionOwnerRecord, task: AgentTask,
                                   context: ModelContext) -> Bool {
        guard preparationState(saved)
            && saved.continuingUserRequestID != nil && saved.retainedExecutionHead != nil
            && saved.providerProcess == nil && saved.stopProof == nil
            && saved.settlementInProgress != true && saved.settlementLocalWorkStopped != false
            && saved.settlementToolsStopped != false else { return false }
        guard saved.cancellationRequested == true else { return true }
        // Stop before the launch-intent boundary cancels this attempt, not
        // its predecessor's authorization for a separately authored message.
        // Require the durable cancellation and joined settlement, never just
        // an absent PID (which is also possible after a failed launch).
        guard saved.state == .notStarted, saved.settlementInProgress == false,
              saved.settlementLocalWorkStopped == true, saved.settlementToolsStopped == true else { return false }
        if saved.runID != nil { return cancelledAttempt(saved, task: task, context: context) }
        // Preparation can end before a TaskRun exists. Its protected request
        // identity and untouched human source are the evidence in that case.
        guard let requestID = saved.continuingUserRequestID,
              let request = try? TaskTurnRequestRepository.request(id: requestID, in: context),
              (try? TaskTurnRequestOwnership.resolve(request, in: context))?.persistentModelID == task.persistentModelID,
              request.kind == .followUp, request.state == .cancelled,
              request.runID == nil, request.startedAt == nil,
              let source = TaskHistoryRead.event(id: request.sourceEventID, in: task),
              source.type == TaskEventTypes.Conversation.userMessage.rawValue, source.run == nil else { return false }
        return true
    }

    private static func cancelledAttempt(_ saved: RuntimeExecutionOwnerRecord, task: AgentTask,
                                         context: ModelContext) -> Bool {
        guard saved.cancellationRequested == true, let runID = saved.runID,
              let request = try? TaskTurnRequestRepository.origin(for: task, runID: runID, in: context),
              saved.continuingUserRequestID == nil || saved.continuingUserRequestID == request.id,
              request.taskID == task.id, request.state == .cancelled,
              request.runID == runID,
              let run = task.runs.first(where: { $0.id == runID }),
              run.status == .cancelled, run.typedStopReason == .cancelled,
              run.completedAt != nil else { return false }
        return true
    }

    private static func settledBasis(_ saved: RuntimeExecutionOwnerRecord, task: AgentTask,
                                     context: ModelContext, excluding ignored: Set<UUID>, requiresSuccess: Bool,
                                     journal: (any RuntimeExecutionOwnerJournalSource)?) -> Bool {
        guard saved.sessionVerificationPending != true, task.isLive, task.modelContext === context,
              saved.taskID == task.id, settledState(saved),
              saved.cancellationRequested != true || cancelledAttempt(saved, task: task, context: context),
              saved.settlementInProgress == false, saved.settlementLocalWorkStopped == true,
              saved.settlementToolsStopped == true,
              saved.resourceClaims != nil,
              let proof = saved.stopProof, proof.executionID == saved.executionID,
              proof.process == saved.providerProcess, proof.reaped,
              proof.process.presence == .absent,
              let runID = saved.runID, let run = task.runs.first(where: { $0.id == runID }),
              proof.processGroupEmpty || (!requiresSuccess && proof.groupObservedEmptyAt != nil
                && run.typedStopReason == .providerRunWallClockExceeded)
                || (!requiresSuccess && saved.stoppedGroupMayEmptyLater && proof.process.processAndGroupAreAbsent),
              settledOutcome(run, requiresSuccess: requiresSuccess,
                cancelled: cancelledAttempt(saved, task: task, context: context)), run.completedAt != nil,
              task.runs.filter({ !ignored.contains($0.id) }).max(by: { $0.startedAt < $1.startedAt })?.id == runID,
              !task.runs.contains(where: { $0.status == .running && !ignored.contains($0.id) }),
              let snapshot = run.executionEnvironmentSnapshotJSON,
              let environment = try? JSONDecoder().decode(WorkspaceExecutionEnvironment.self, from: Data(snapshot.utf8)),
              // The provider's own process is on this Mac, which is what the
              // proof above speaks for. A container its commands used is one
              // more tool effect this does not certify: the reservation keeps it.
              !environment.providerRunsInsideContainer else { return false }
        // Imported event JSON cannot authorize a continuation. Every retained
        // receipt must still be readable from the protected journal.
        return (try? (journal ?? RuntimeExecutionOwner.store(in: context)).retainedReceipts(of: saved)) != nil
    }

    private static func settledOutcome(_ run: TaskRun, requiresSuccess: Bool, cancelled: Bool) -> Bool {
        if run.status == .completed { return run.typedStopReason == .completed }
        if !requiresSuccess, run.status == .cancelled { return cancelled }
        guard !requiresSuccess, let reason = run.typedStopReason,
              reason != .completed, reason != .cancelled else { return false }
        switch run.status {
        case .failed, .timeout, .budgetExceeded: return true
        case .running, .completed, .cancelled: return false
        }
    }

    /// This run ended cleanly and still reserves its folder only for a
    /// stopped run before it, whose tools were proven stopped and whose group
    /// is gone. Its own validation may run; the reservation stays for Retry
    /// and other tasks. The flag passes from each execution to the next, so
    /// every one back to where it began has to be clean by itself.
    static func onlyReservesForStoppedGroup(_ saved: RuntimeExecutionOwnerRecord, context: ModelContext) -> Bool {
        guard saved.inheritedToolUncertainty == true, endedCleanly(saved),
              let history = try? RuntimeExecutionOwner.store(in: context).retainedExecutions(of: saved) else { return false }
        for earlier in history {
            guard endedCleanly(earlier) || stoppedCleanly(earlier) else { return false }
            if earlier.inheritedToolUncertainty != true { return stoppedCleanly(earlier) }
        }
        return false
    }

    /// Nothing but what it inherited stands in the way of replacing it. A
    /// workspace decision's uncertainty is about other tasks, never this.
    private static func endedCleanly(_ saved: RuntimeExecutionOwnerRecord) -> Bool {
        guard saved.workspaceContinuationRequestID == nil,
              saved.state != .notStarted || !saved.hasProviderLaunch else { return false }
        var own = saved
        own.inheritedToolUncertainty = false
        return own.canReplace || own.canRecoverPreparation
    }

    /// Asked only of a retained receipt. Its group was found empty before the
    /// next message was admitted, which is what retained it, so the group is
    /// not asked again: its number may belong to another process by now.
    private static func stoppedCleanly(_ saved: RuntimeExecutionOwnerRecord) -> Bool {
        var own = saved
        own.inheritedToolUncertainty = false
        return saved.workspaceContinuationRequestID == nil && own.stoppedGroupMayEmptyLater && !own.hasUnverifiedTools
            && own.settlementInProgress != true && own.settlementLocalWorkStopped != false
    }

    static func permits(task: AgentTask, request: TaskTurnRequest?, context: ModelContext) -> Bool {
        guard let saved = try? RuntimeExecutionOwner.existing(task: task, context: context) else { return false }
        return permits(saved, task: task, request: request, context: context)
    }

    static func retainingClaims(_ prior: RuntimeExecutionOwnerRecord,
                                additional: [TaskResourceLockClaim], requestID: UUID?) -> [TaskResourceLockClaim] {
        // Admission archives the predecessor before saving this successor.
        // Session protection is projected from that chain; copying its sessions
        // into every successor would eventually make the receipt unreadable.
        // A prior whose reservation ended holds nothing to carry over: its
        // folders may have other writers now, and admission only checked `additional`.
        let inherited = prior.resourcesReleased == true ? []
            : (prior.resourceClaims ?? []).filter { $0.resourceKind != .nativeSession }
        let claims = (inherited + additional).map {
            TaskExecutionResourceClaim(kind: $0.resourceKind, key: $0.resourceKey,
                access: $0.accessMode == .write ? .exclusive : .shared, readConsistency: $0.readConsistency)
        }
        return TaskExecutionResourceBroker.lockClaims(for: claims, taskID: prior.taskID,
            requestID: requestID, runMode: "user_continuation")
    }
}
