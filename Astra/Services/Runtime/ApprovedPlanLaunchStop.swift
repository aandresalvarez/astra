import Foundation
import SwiftData
import ASTRAModels
import ASTRAPersistence

/// A Stop that arrives while an approved plan's task folder is walked,
/// before its run starts. The task was admitted to Running and no execution
/// owner exists yet to settle it, so it is cancelled here, as a Stop before
/// any other launch is, instead of staying Running with no worker.
@MainActor
enum ApprovedPlanLaunchStop {
    static func settle(task: AgentTask, request: TaskTurnRequest?, modelContext: ModelContext) {
        guard !task.isDeleted, task.modelContext != nil else { return }
        if task.status != .cancelled {
            TaskRunLifecycleService.cancelTask(task, modelContext: modelContext, source: .userAction)
        }
        // The plan's request ends cancelled, not failed, as a Stop before
        // any other launch leaves it; never a request another task owns.
        if let request, !request.isDeleted, request.modelContext != nil,
           (try? TaskTurnRequestOwnership.resolve(request, in: modelContext))?.persistentModelID == task.persistentModelID {
            _ = TaskTurnRequestStateMachine.transition(request, to: .cancelled, terminalReason: "cancelled_by_user")
        }
        WorkspacePersistenceCoordinator.saveAndAutoExport(workspace: task.workspace, modelContext: modelContext)
    }
}
