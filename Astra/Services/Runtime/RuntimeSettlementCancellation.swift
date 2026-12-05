import Foundation
import SwiftData
import ASTRAModels

/// Cancellation wins at each outcome commit boundary, including validation
/// that returns after the provider itself has already finished successfully.
@MainActor
enum RuntimeSettlementCancellation {
    static func isCancelled(_ task: AgentTask) -> Bool {
        Task.isCancelled || task.status == .cancelled || RuntimeSettlementExecutionScope.current?.isCancelled == true
    }

    /// Deleted (a task's runs go with it) while settlement waited: nothing
    /// may be read from either again, or written to.
    static func isGone(task: AgentTask, run: TaskRun) -> Bool {
        task.isDeleted || task.modelContext == nil || run.isDeleted || run.modelContext == nil
    }

    /// True when settlement must stop here: the task was cancelled, which
    /// this records, or it or its run was deleted, which leaves both alone.
    @discardableResult
    static func applyIfNeeded(task: AgentTask, run: TaskRun, context: ModelContext) -> Bool {
        if isGone(task: task, run: run) { return true }
        guard isCancelled(task) else { return false }
        run.status = .cancelled
        run.typedStopReason = .cancelled
        TaskStateMachine.cancelFromRuntime(task, modelContext: context)
        return true
    }
}
