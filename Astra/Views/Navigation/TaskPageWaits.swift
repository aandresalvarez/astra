import Foundation
import SwiftData
import ASTRAModels

/// The tasks that cannot go on until the person was at their page. The bar, the
/// header and every list of tasks get this one value, as they get the stops of
/// the capabilities, so they cannot disagree about a task.
struct TaskPageWaits: Equatable, Sendable {
    /// By the model of the task, as `TaskPages` knows it.
    var byTask: [PersistentIdentifier: TaskPageWait] = [:]

    /// Why this task needs the person, or nil when it does not. It comes before
    /// everything else a list can say about the task.
    ///
    /// A closed task asks for nothing, nor does one in an archived workspace, and
    /// a draft is on no list. A sign-in stops the task in the middle of its run,
    /// so it counts while the task runs. A page that the person kept counts only
    /// until their next message: that one starts the task again.
    func wait(of task: AgentTask, activity: TaskActivityPresentation? = nil) -> TaskPageWait? {
        // Nearly always. The lists ask this about every task they have.
        guard !byTask.isEmpty, let wait = byTask[task.persistentModelID],
              !task.isDone, task.workspace?.isArchived != true else { return nil }
        let status = task.status
        guard status != .draft else { return nil }
        switch wait {
        case .signIn: return wait
        case .control:
            let isIdle = (activity?.kind ?? .idle) == .idle && status != .running && status != .queued
            return isIdle ? wait : nil
        }
    }

    /// The ones among these tasks that wait at their page.
    func tasks(
        among tasks: [AgentTask], activities: [PersistentIdentifier: TaskActivityPresentation]
    ) -> Set<PersistentIdentifier> {
        guard !byTask.isEmpty else { return [] }
        return Set(tasks.lazy.filter(\.isLive).filter {
            wait(of: $0, activity: activities[$0.persistentModelID]) != nil
        }.map(\.persistentModelID))
    }
}

extension TaskPages {
    /// A view that reads this runs again when a task starts or stops to wait,
    /// and not for what else happens on a page.
    var waitingTasks: TaskPageWaits { TaskPageWaits(byTask: waits) }
}
