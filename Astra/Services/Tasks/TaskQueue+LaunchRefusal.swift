import Foundation
import SwiftData
import ASTRAModels
import ASTRAPersistence

/// A saved request that cannot start says so. Every one of these answers used
/// to be an empty `Task`: the send saved its request, nothing ran, the task
/// kept showing "Ready to run" and the log had no line to explain it.
extension TaskQueue {
    /// The request `task` is about to start, or nil once the reason it cannot
    /// start is in the log, and in the task too when no retry of the same
    /// request would change it.
    @MainActor
    func requestToLaunch(id requestID: UUID, for task: AgentTask, in modelContext: ModelContext) -> TaskTurnRequest? {
        let saved: TaskTurnRequest?
        let owner: AgentTask?
        do {
            saved = try TaskTurnRequestRepository.request(id: requestID, in: modelContext)
            owner = try saved.flatMap { try TaskTurnRequestOwnership.checkedResolve($0, in: modelContext) }
        } catch {
            // Still saved and active: the next signal or restart asks again.
            auditRefusedLaunch(requestID, of: task, reason: "request_unreadable")
            return nil
        }
        guard let request = saved else {
            auditRefusedLaunch(requestID, of: task, reason: "request_missing")
            return nil
        }
        // Stopped or finished before this signal arrived: nothing to report.
        guard request.state.isActive else { return nil }
        guard let owner else {
            auditRefusedLaunch(requestID, of: task, reason: "task_owner_unresolved")
            // The task's own list of requests leaves this one out, so only an
            // event in the conversation can tell the person.
            TaskEventInsertionService.insert(TaskEvent(
                task: task,
                eventType: TaskEventTypes.System.error,
                payload: Self.unresolvedOwnerNotice
            ), into: modelContext)
            failPersistedTurn(request, reason: "task_owner_unresolved", modelContext: modelContext)
            return nil
        }
        guard owner.persistentModelID == task.persistentModelID else {
            auditRefusedLaunch(requestID, of: task, reason: "request_owned_by_another_task")
            return nil
        }
        do {
            guard try TaskHistoryRead.checkedRecord(id: request.sourceEventID, in: task) != nil else {
                auditRefusedLaunch(requestID, of: task, reason: "source_event_missing")
                failPersistedTurn(request, reason: "source_event_missing", modelContext: modelContext)
                return nil
            }
        } catch {
            auditRefusedLaunch(requestID, of: task, reason: "source_event_unreadable")
            return nil
        }
        return request
    }

    static let unresolvedOwnerNotice =
        "ASTRA saved this request but could not match it to this task, so nothing was started. Send it again. If this keeps happening, download a bundle from the Logs window and report it."

    private func auditRefusedLaunch(_ requestID: UUID, of task: AgentTask, reason: String) {
        AppLogger.audit(.workerBlocked, category: "Queue", taskID: task.id, fields: [
            "reason": reason,
            "operation": "signal_execution_request",
            "request_id": requestID.uuidString
        ], level: .error)
    }
}
