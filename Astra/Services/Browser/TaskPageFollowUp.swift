import Foundation
import SwiftData
import ASTRACore
import ASTRAModels

/// The message that lets a task go on after the person was at its page. Only for
/// a run that ended while it waited, or was told to; another one goes on by
/// itself (`TaskPages.owedMessage`).
@MainActor
enum TaskPageFollowUp {
    static let source = "task_page_give_back"

    /// Sends what the person would write, as the composer of the task sends it.
    /// Returns whether it sent. It does not for a task that takes no message now
    /// (`canSend`), and the message is still owed then. A fork that is read only
    /// takes none until its files are free, and its conversation says why, once.
    @discardableResult
    static func send(after wait: TaskPageWait, to task: AgentTask, taskQueue: TaskQueue, modelContext: ModelContext) -> Bool {
        guard canSend(to: task, in: modelContext) else { return false }
        if let reason = TaskForkPolicyService.readOnlyReason(for: task) {
            TaskForkPolicyService.recordReadOnlyBlock(reason, for: task, modelContext: modelContext)
            return false
        }
        let traceID = AuditTrace.make("task-page")
        AppLogger.breadcrumb(action: "task_page_follow_up_sent", category: "UI", taskID: task.id, traceID: traceID, fields: [
            "source": source,
            "runtime": task.runtimeID ?? "none",
            "model": task.model,
            "workspace_id": task.workspace?.id.uuidString ?? "none",
            "task_status": task.status.rawValue
        ])
        // A failure is in the log already, and the person can still write to the
        // task themselves.
        let result = TaskConversationContinuationService.continueConversation(
            message: TaskPageWords.message(after: wait),
            attachmentPaths: [],
            task: task,
            policyLevel: policyLevel(for: task),
            source: source,
            traceID: traceID,
            taskQueue: taskQueue,
            modelContext: modelContext
        )
        if case .success = result { return true }
        return false
    }

    /// Whether the task takes a message now. Not while it runs, and not while a
    /// request of the run that just ended is still open: that can close in a later
    /// save, so whoever has a message for the task tries again after each save,
    /// and takes it (`TaskPages.takeOwedMessage`) only when `send` sent it. A
    /// closed task stays closed: a message would open it again. One that the
    /// person stopped stays stopped, and one that asks for a permission waits for
    /// that answer first.
    static func canSend(to task: AgentTask, in modelContext: ModelContext) -> Bool {
        guard task.isLive, !task.isDone, !WorkspaceArchiveGate.refuses(task) else { return false }
        switch task.status {
        case .draft, .queued, .running, .cancelled: return false
        case .pendingUser where TaskRuntimePermissionOpenRequestStore.latestRequestPayload(for: task) != nil: return false
        case .pendingUser, .completed, .failed, .budgetExceeded: break
        }
        // A message that waits starts the task by itself. When the store cannot
        // say, a second one would be worse than none.
        guard let waiting = try? TaskTurnRequestRepository.activeRequests(for: task, in: modelContext) else { return false }
        return waiting.isEmpty
    }

    /// What the composer of this task shows when it opens.
    static func policyLevel(for task: AgentTask, defaults: UserDefaults = .standard) -> AgentPolicyLevel {
        TaskPolicyStore.latestSelectedLevel(for: task) ?? AgentPolicyDefaults.effectiveLevel(
            workspace: task.workspace,
            globalDefaultRaw: defaults.string(forKey: AppStorageKeys.defaultAgentPolicyLevel)
                ?? AgentPolicyLevel.review.rawValue,
            skipPermissions: defaults.bool(forKey: AppStorageKeys.skipPermissions)
        )
    }
}
