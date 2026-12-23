import Foundation
import ASTRAModels

/// What Stop does to the requests of the run it stopped. The provider has a few
/// seconds to close after Stop, and until then it can still ask ASTRA to act.
enum StoppedRunRequests {
    /// Whether the run was stopped, read again right before a write goes out.
    /// Narrower than `GitHubChangeService.isOpen`: a run that ended or failed on
    /// its own still gets the write it asked for before that. The run is read
    /// as well as the task, since a follow-up sets the task running again, and
    /// the task counts only while the run is open: once the run has ended, a
    /// Stop on the task was for a later run.
    static func wasStopped(_ run: TaskRun, task: AgentTask) -> Bool {
        run.status == .cancelled || (run.completedAt == nil && task.status == .cancelled)
    }
}

/// The ways one provider process has to ask ASTRA for something. They stay open
/// to answer, so that a stopped provider is told why nothing was done.
struct RunRequestChannels {
    let relay: WorkspaceCommandRelayBroker?
    let broker: any HostControlBrokerSessionManaging
    let browsers: ShelfBrowserBridgeRegistry
    let owner: ShelfBrowserOwner
    let runID: UUID?

    func refuseNewRequests() {
        relay?.refuseNewCommands()
        broker.refuseNewRequests(taskID: owner.taskID, runID: runID)
        browsers.refuseNewRequests(of: owner)
    }
}
