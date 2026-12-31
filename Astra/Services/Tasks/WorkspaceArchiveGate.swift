import Foundation
import ASTRAModels

/// Nothing starts in an archived workspace. Archiving stops what ran and
/// waited there; this is what keeps anything new out until a person restores
/// it. Asked where a turn is accepted, again where one is launched (a request
/// can be saved from before), where a routine is due, and where an app acts.
enum WorkspaceArchiveGate {
    /// The end of a turn that was refused, as the request and the log keep it.
    static let refusalReason = "workspace_archived"

    static func refuses(_ task: AgentTask) -> Bool { task.workspace?.isArchived == true }

    /// For an answer that arrives late: the task can be gone by then, or its
    /// workspace archived, and what was stopped writes nothing any more.
    static func dropsAnswer(for task: AgentTask) -> Bool { !task.isLive || refuses(task) }

    static func requireInUse(_ workspace: Workspace) throws {
        guard workspace.isLive, !workspace.isArchived else { throw WorkspaceArchivedError() }
    }
}

struct WorkspaceArchivedError: LocalizedError, Equatable {
    var errorDescription: String? { "This workspace is archived. Restore it to run anything in it." }
}

/// What stops when a workspace is archived. The question before archiving
/// names it, and there is no question when there is nothing to name.
struct WorkspaceArchiveWork: Equatable {
    var runningTasks = 0
    var waitingTasks = 0
    var routines = 0

    var isEmpty: Bool { self == WorkspaceArchiveWork() }

    init(runningTasks: Int = 0, waitingTasks: Int = 0, routines: Int = 0) {
        self.runningTasks = runningTasks
        self.waitingTasks = waitingTasks
        self.routines = routines
    }

    /// `turnsInLine`: tasks with an accepted turn that has not ended. A
    /// finished task with a follow-up in line waits, whatever its status says.
    init(in workspace: Workspace, turnsInLine: Set<UUID> = []) {
        for task in workspace.tasks where task.isLive {
            if task.status == .running {
                runningTasks += 1
            } else if task.status == .queued || turnsInLine.contains(task.id) {
                waitingTasks += 1
            }
        }
        routines = workspace.schedules.filter { $0.isLive && $0.isEnabled }.count
    }
}
