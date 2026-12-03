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
    static func settle(task: AgentTask, modelContext: ModelContext) {
        guard !task.isDeleted, task.modelContext != nil, task.status != .cancelled else { return }
        TaskRunLifecycleService.cancelTask(task, modelContext: modelContext, source: .userAction)
        WorkspacePersistenceCoordinator.saveAndAutoExport(workspace: task.workspace, modelContext: modelContext)
    }
}
