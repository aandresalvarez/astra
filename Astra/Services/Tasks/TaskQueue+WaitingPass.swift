import Foundation
import SwiftData

/// What the last pass of the dispatch loop that started nothing was refused on.
///
/// While a request waits for a folder, the loop parks for half a second and
/// looks again. Each look asked every waiting request's admission in full: the
/// task's journal receipt and its retained lineage, the plan in its history,
/// its claims twice, and its waiting line. In a task with 77,000 events and 95
/// retained executions that took about 280 ms of the main thread per pass in a
/// debug build, a third of the main thread for as long as the wait lasted.
///
/// The answer changes only when what it was asked on changes, so a pass whose
/// inputs match the last refusal parks without asking again:
/// - What admission reads in memory moves `admissionInputsGeneration` when it
///   is set: the locks held in this process, the locks read from the journal,
///   whether that read failed, and the tasks at work.
/// - So does every wake of the loop: a lock released, a run ended, a request
///   sent, cancelled or moved, a person's decision, a remote refresh.
/// - The requests waiting and those already dispatched are compared directly.
///   The projection is still read on every pass, so a request saved without
///   a wake is asked about on the next pass.
///
/// What carries no signal (a process that exits, a journal another ASTRA
/// instance writes, a task edited in place) is caught by the count: the pass
/// that asks the release rule moves the generation, and no refusal is reused
/// more than nine passes in a row. The whole question is asked again at least
/// every tenth pass, as the release rule already was.
struct WaitingPassInputs: Equatable {
    let generation: UInt64
    /// Each task's head request, in the order admission asks them.
    let requests: [UUID]
    let dispatched: Set<UUID>
}

struct RefusedWaitingPass {
    let inputs: WaitingPassInputs
    /// Whether a request waited for a resource, which keeps the release rule's count going.
    let resourceBlocked: Bool
    var reused = 0
}

extension TaskQueue {
    @MainActor
    func waitingPassInputs(_ projection: ExecutionRequestAdmissionScheduler.Projection,
                           dispatched: Set<UUID>) -> WaitingPassInputs {
        WaitingPassInputs(generation: admissionInputsGeneration, requests: projection.ordered.map(\.request.id),
                          dispatched: dispatched)
    }

    /// Parks a pass whose inputs match the last refusal, as that pass parked,
    /// and says whether it did. A pass it does not park asks admission in full.
    @MainActor
    func parkUnchangedWaitingPass(_ inputs: WaitingPassInputs, in context: ModelContext) async -> Bool {
        guard var refused = refusedWaitingPass, refused.inputs == inputs,
              refused.reused < Self.waitingOwnershipRefreshInterval - 1 else {
            #if DEBUG
            observedAdmissionPassCount += 1
            #endif
            return false
        }
        refused.reused += 1
        refusedWaitingPass = refused
        refreshOwnershipWhileWaiting(blocked: refused.resourceBlocked, in: context)
        await waitForDispatchSignal(fallback: waitingPassFallback)
        return true
    }
}
