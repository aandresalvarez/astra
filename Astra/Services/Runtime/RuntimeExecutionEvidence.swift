import Darwin
import Foundation
import SwiftData
import ASTRAModels

/// OS identities, not bare PIDs or a model's judgment, fence recovered work.
struct RuntimeProcessIdentity: Codable, Equatable, Sendable {
    let pid: Int32
    let startedSeconds: UInt64
    let startedMicroseconds: UInt64

    static func read(_ pid: Int32) -> Self? {
        guard pid > 0 else { return nil }
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return .init(pid: pid, startedSeconds: info.pbi_start_tvsec, startedMicroseconds: info.pbi_start_tvusec)
    }

    enum Presence { case present, absent, unknown }
    var presence: Presence {
        if let current = Self.read(pid) { return current == self ? .present : .absent }
        if kill(pid, 0) == -1 && errno == ESRCH { return .absent }
        // Another user's process holds this PID now, which is common after a
        // restart. The process table still says when it started, and a
        // different start is a different process.
        guard let current = Self.readFromProcessTable(pid) else { return .unknown }
        return current == self ? .present : .absent
    }

    /// Start time from the kernel process table, readable for any user's process.
    private static func readFromProcessTable(_ pid: Int32) -> Self? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.size
        var name: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard pid > 0, sysctl(&name, 4, &info, &size, nil, 0) == 0, size == MemoryLayout<kinfo_proc>.size,
              info.kp_proc.p_pid == pid, info.kp_proc.p_un.__p_starttime.tv_sec > 0 else { return nil }
        return .init(pid: pid, startedSeconds: UInt64(info.kp_proc.p_un.__p_starttime.tv_sec),
                     startedMicroseconds: UInt64(info.kp_proc.p_un.__p_starttime.tv_usec))
    }

    /// AgentExecutionScopedProcess starts a group with the provider's PID.
    /// Require both numbers to be unused. A recycled PID or EPERM is inconclusive.
    var processAndGroupAreAbsent: Bool {
        pid > 1 && kill(pid, 0) == -1 && errno == ESRCH && kill(-pid, 0) == -1 && errno == ESRCH
    }
}

/// The container a run's project commands used. The Mac's process table cannot
/// look inside it, so Docker answers for it, by name, after the provider ended.
struct RuntimeContainerStopObservation: Codable, Equatable, Sendable {
    let name: String
    /// When Docker confirmed the container stopped or was not there, with no
    /// process of the launch left on this Mac that could start it again. Nil
    /// otherwise. Only the workspace tool starts a container under this name.
    var endedAt: Date? = nil
}

struct RuntimeExecutionStopProof: Codable, Equatable, Sendable {
    let executionID: UUID
    let process: RuntimeProcessIdentity
    let reaped: Bool
    let processGroupEmpty: Bool
    let toolsStopped: Bool
    let remoteWorkExcluded: Bool
    let capturedAt: Date
    var managedSSHOnly: Bool? = nil
    /// A later local observation for a new human turn. Replacement still requires the original proof.
    var groupObservedEmptyAt: Date? = nil
    /// Present when the transcript could not show that no tool ran and the
    /// process table was asked instead. `toolsStopped` then records its
    /// answer, unless the launch had an SSH route: there the observation is
    /// kept for the reservation and `toolsStopped` stays false.
    var localSurvivors: RuntimeLocalSurvivorObservation? = nil
    /// Present when this Mac restarted after every execution of the owner
    /// ended. `toolsStopped` then records that nothing local outlived it.
    var hostRestart: RuntimeHostRestartObservation? = nil
    /// Present when project commands ran in a container. Until it has ended,
    /// a clean process table does not prove that the tools stopped.
    var container: RuntimeContainerStopObservation? = nil
    var permitsReplacement: Bool { reaped && processGroupEmpty && toolsStopped && remoteWorkExcluded }

    /// Tools that ran are stopped when nothing they started is alive. Only a
    /// reaped provider with an empty group can be answered this way. Where a
    /// tool could also reach another machine, the process table answers for
    /// this Mac only: the observation is recorded and the tools stay unproven.
    func observing(_ observation: RuntimeLocalSurvivorObservation) -> Self {
        guard !toolsStopped, reaped, processGroupEmpty else { return self }
        var result = Self(executionID: executionID, process: process, reaped: reaped, processGroupEmpty: processGroupEmpty,
            toolsStopped: remoteWorkExcluded && observation.clean && containerEnded, remoteWorkExcluded: remoteWorkExcluded, capturedAt: capturedAt,
            managedSSHOnly: managedSSHOnly, groupObservedEmptyAt: groupObservedEmptyAt)
        result.localSurvivors = observation
        result.hostRestart = hostRestart
        result.container = container
        return result
    }

    /// No container, or one that Docker confirmed is gone.
    var containerEnded: Bool { container.map { $0.endedAt != nil } ?? true }

    /// Docker confirmed the container is gone. The process table still has to
    /// answer for what the launch started on this Mac.
    func endingContainer(at date: Date) -> Self {
        guard var ended = container else { return self }
        ended.endedAt = date
        var result = self
        result.container = ended
        return localSurvivors.map(result.observing) ?? result
    }

    /// No local process outlives a restart. Only a reaped provider with an
    /// empty group and no possible remote work can be answered this way.
    func restarted(_ observation: RuntimeHostRestartObservation) -> Self {
        guard reaped, processGroupEmpty, remoteWorkExcluded, capturedAt < observation.bootedAt else { return self }
        var result = Self(executionID: executionID, process: process, reaped: reaped, processGroupEmpty: processGroupEmpty,
            toolsStopped: true, remoteWorkExcluded: remoteWorkExcluded, capturedAt: capturedAt,
            managedSSHOnly: managedSSHOnly, groupObservedEmptyAt: groupObservedEmptyAt)
        result.localSurvivors = localSurvivors
        result.hostRestart = observation
        result.container = container
        return result
    }
}

struct RuntimeRecoveryLimits: Codable, Equatable, Sendable {
    var tokenCeiling: Int
    var turnsRemaining: Int
    var secondsRemaining: TimeInterval
    var tokensSpent: Int
    var costSpent: Double
    var tokensRemaining: Int { tokenCeiling == Int.max ? Int.max : max(0, tokenCeiling - tokensSpent) }
}

/// A container and the Docker it is in. Another Docker does not know it, and
/// its "no such container" would say nothing.
struct RuntimePreparationContainer: Codable, Equatable, Sendable {
    var name: String
    var endpoint: String?
}

/// Where a run's own container is, and what it was made from. The Docker in
/// use and the image a name stands for can both change during the run.
struct RuntimeRunContainer: Codable, Equatable, Sendable {
    var endpoint: String?
    var imageID: String
}

struct RuntimeExecutionOwnerRecord: Codable, Equatable, Sendable {
    enum State: String, Codable, Sendable {
        case notStarted, preparing, launching, working, waitingForInput, finished, stopped, unverified
    }
    let taskID: UUID
    var taskOwnerID: PersistentIdentifier? = nil
    var legacyReferenceOwnerID: UUID? = nil
    let ownerID: UUID
    var executionID: UUID
    var runID: UUID?
    let appProcess: RuntimeProcessIdentity
    var providerProcess: RuntimeProcessIdentity?
    var runtime: String
    var sessionID: String?
    var state: State
    var limits: RuntimeRecoveryLimits
    var stopProof: RuntimeExecutionStopProof?
    /// A disclosed native identity must be verified before even a clean process
    /// receipt can authorize replacement. Persisted across crash/restart.
    var sessionVerificationPending: Bool? = nil
    var inheritedToolUncertainty: Bool? = nil
    var settlementInProgress: Bool? = nil
    var settlementLocalWorkStopped: Bool? = nil
    var settlementToolsStopped: Bool? = nil
    var resourceClaims: [TaskResourceLockClaim]? = nil
    var providerSharedStateKey: String? = nil
    var providerSharedStateReleased: Bool? = nil
    /// Optional presentation facts owned by this execution; older journals decode unchanged.
    var preparationStage: String? = nil
    var preparationResource: String? = nil
    /// Containers in which project code may run before a provider exists: the
    /// task's own, where the project's setup runs. A name leaves the list when Docker
    /// confirms that container is stopped or gone, and all of them when a
    /// provider starts, whose stop proof answers from then on.
    var preparationContainers: [RuntimePreparationContainer]? = nil
    /// The container the bound run's commands ran in, for its checks.
    var runContainer: RuntimeRunContainer? = nil
    /// Successful launches in the bound run, retained when a fallback clears its current process.
    var providerLaunchCount: Int? = nil
    var resourcesReleased: Bool? = nil
    /// Why the reservation ended, when `RuntimeReservationRelease` ended it.
    var reservationRelease: RuntimeReservationReleaseRecord? = nil
    /// Exact registered SSH inventory for a settled process; managed helper
    /// attempts still need protected no-dispatch evidence before release.
    var pendingSSHJobSetDigest: String? = nil
    var cancellationRequested: Bool? = nil
    /// The pre-journal run that `RuntimeRecoveryLegacyReconciliation` admitted this owner on.
    var legacySettledRunID: UUID? = nil
    /// Original protected process evidence retained by SSH release reconciliation.
    var hostNoToolReconciliationOriginalProof: RuntimeExecutionStopProof? = nil
    /// Linked immutable receipts retained by an explicit continuation. Cleanup
    /// uncertainty and reservations belong to the logical owner across turns.
    var retainedExecutionHead: UUID? = nil
    var retainedProviderSharedStateKeys: [String]? = nil
    /// A host reboot verified for readers of an older Antigravity settings claim.
    var legacyProviderReadObservation: ProviderSharedStateReadObservation? = nil
    var continuingUserRequestID: UUID? = nil
    /// Protected, request-scoped user permission to continue a reserved workspace.
    var workspaceContinuationRequestID: UUID? = nil
    var automaticRestarts = 0
    var updatedAt: Date

    /// A new user instruction is distinct from replaying unfinished work. It
    /// still cannot compete with the old provider or its local process group.
    var hasUnverifiedTools: Bool {
        sessionVerificationPending == true || pendingSSHJobSetDigest != nil || inheritedToolUncertainty == true || stopProof?.toolsStopped == false
            || stopProof?.remoteWorkExcluded == false || settlementToolsStopped == false
    }

    var hasProviderLaunch: Bool { (providerLaunchCount ?? 0) > 0 || providerProcess != nil }

    /// This execution ended with an explicit zero provider launches and holds
    /// no earlier execution of its own task. Uncertainty it inherited from a
    /// workspace decision describes other tasks' receipts, which keep their
    /// own reservations; it started nothing that could need verifying.
    var endedBeforeLaunch: Bool {
        state == .notStarted && providerLaunchCount == 0 && providerProcess == nil && stopProof == nil
            && retainedExecutionHead == nil && sessionVerificationPending != true && pendingSSHJobSetDigest == nil
            && settlementToolsStopped != false
    }

    /// A legacy "not started" label can follow a fallback that already spent tokens.
    /// Replaying a message or clearing a reader requires explicit zero launches for this run.
    func provesNoProviderLaunch(for run: TaskRun) -> Bool {
        state == .notStarted && runID == run.id && runtime == run.runtimeID && providerLaunchCount == 0
            && providerProcess == nil && stopProof == nil && run.tokensUsed == 0
            && run.inputTokens == 0 && run.outputTokens == 0 && run.costUSD == 0
    }

    // A new instruction cannot bypass cleanup required of an automatic retry.
    var canAcceptUserTurn: Bool { canReplace }

    /// A person stopped this run and its process group was not yet empty at the
    /// one look its exit took. Nothing else would ever look again, so the group
    /// is asked while a message of theirs waits, sent now or saved before a
    /// restart. It admits only this owner's next message. A run that could
    /// reach another machine is left out: the group speaks for this Mac only.
    var stoppedGroupMayEmptyLater: Bool {
        guard cancellationRequested == true, resourcesReleased != true, let stopProof else { return false }
        return stopProof.reaped && !stopProof.processGroupEmpty && stopProof.remoteWorkExcluded
    }

    var canRecoverPreparation: Bool {
        state == .preparing && providerProcess == nil && !hasUnverifiedTools && preparationContainers == nil && appProcess.presence == .absent
            && settlementInProgress != true && settlementLocalWorkStopped != false
    }

    var canBeginNewTurn: Bool { state == .finished && canAcceptUserTurn }

    var canReplace: Bool {
        guard settlementInProgress != true, settlementLocalWorkStopped != false, preparationContainers == nil,
              !hasUnverifiedTools || endedBeforeLaunch else { return false }
        if state == .notStarted { return true }
        guard state == .stopped || state == .finished,
              let proof = stopProof, proof.executionID == executionID,
              proof.process == providerProcess, proof.permitsReplacement else { return false }
        return proof.process.presence == .absent
    }
}

struct RuntimeSessionInspection: Equatable {
    enum State: String { case working, waitingForInput, finished, stopped, unknown }
    let state: State
    let canReconnect: Bool
    let canReplace: Bool
    let message: String

    static func inspect(_ record: RuntimeExecutionOwnerRecord, ownedHere: Bool) -> Self {
        if ownedHere && (record.state == .preparing || record.state == .launching) {
            return .init(state: .working, canReconnect: true, canReplace: false,
                message: "The existing execution owner is starting this task. ASTRA kept that attempt and did not launch another.")
        }
        if let process = record.providerProcess, process.presence == .present {
            let waiting = record.state == .waitingForInput
            return .init(state: waiting ? .waitingForInput : .working, canReconnect: ownedHere, canReplace: false,
                message: waiting ? (ownedHere ? "The existing session is waiting for input. Continue in this task; no replacement was started."
                    : "The previous session is waiting for input, but its connection could not be restored. ASTRA kept it and blocked a competing attempt.")
                    : (ownedHere ? "ASTRA reconnected to the existing running session. No new attempt was started."
                        : "The previous provider is still running. ASTRA cannot reconnect to its output channel; recovery is blocked to prevent competing attempts."))
        }
        if record.canReplace || record.canBeginNewTurn {
            return .init(state: record.state == .finished ? .finished : .stopped,
                canReconnect: record.sessionID?.isEmpty == false, canReplace: record.canReplace,
                message: record.state == .finished ? "The existing session has finished. Its result and context are preserved."
                    : "The previous execution and its relevant tools are confirmed stopped. The saved session can continue within its remaining limits.")
        }
        return .init(state: .unknown, canReconnect: false, canReplace: false,
            message: "ASTRA cannot confirm that the previous execution and all relevant tools stopped. Recovery is blocked; the task context and remaining limits are preserved.")
    }
}
