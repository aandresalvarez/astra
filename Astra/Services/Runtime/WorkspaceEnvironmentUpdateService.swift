import Foundation
import SwiftData
import ASTRACore
import ASTRAModels
import ASTRAPersistence

/// The one place that changes where new work runs without the person choosing
/// it: the project's container files changed, or the image said where the
/// project goes. Each change is saved, audited, and written to the draft's
/// history. A task that already ran is never passed here.
@MainActor
enum WorkspaceEnvironmentUpdateService {
    /// New work uses the project's container as its files define it now, with
    /// the choices the person made about it. True when anything changed.
    @discardableResult
    static func follow(_ definitions: [WorkspaceExecutionEnvironment], workspace: Workspace, draft: AgentTask?) -> Bool {
        update(workspace: workspace, draft: draft, result: "definition_changed", stage: .definitionChanged) { saved in
            guard let current = saved.current(in: definitions), current.definitionID != saved.definitionID else { return nil }
            return current.keepingChoices(of: saved)
        }
    }

    /// A plain Dockerfile's image says where the project goes, and says it
    /// again when the image is another one.
    @discardableResult
    static func settle(
        _ answer: WorkspaceContainerPreparer.ImageAnswer, for environmentID: String, workspace: Workspace, draft: AgentTask?
    ) -> Bool {
        update(workspace: workspace, draft: draft, result: "image_path_settled", stage: nil) { saved in
            guard saved.id == environmentID, saved.kind == .dockerfile, saved.imageDigest != answer.imageID else { return nil }
            var environment = saved
            environment.containerWorkingDirectory = answer.workspacePath
            environment.imageDigest = answer.imageID
            return environment
        }
    }

    private static func update(
        workspace: Workspace, draft: AgentTask?, result: String, stage: WorkspaceContainerPreparationEvent.Stage?,
        _ next: (WorkspaceExecutionEnvironment) -> WorkspaceExecutionEnvironment?
    ) -> Bool {
        var changed = false
        if let environment = next(ExecutionEnvironmentStore.decode(workspace.activeExecutionEnvironmentJSON)) {
            workspace.activeExecutionEnvironmentJSON = ExecutionEnvironmentStore.encode(environment)
            workspace.updatedAt = Date()
            audit(result, environment, taskID: nil)
            changed = true
        }
        if let draft, let environment = next(ExecutionEnvironmentStore.decode(draft.executionEnvironmentSnapshotJSON)) {
            draft.executionEnvironmentSnapshotJSON = ExecutionEnvironmentStore.encodeSnapshot(environment)
            draft.updatedAt = Date()
            if let stage, let modelContext = draft.modelContext {
                modelContext.insert(TaskEvent.structuredPayloadEvent(
                    task: draft, eventType: WorkspaceContainerPreparationEvent.eventType,
                    payload: WorkspaceContainerPreparationEvent(stage: stage, image: environment.image ?? environment.displayName),
                    fallbackPayload: "{}"
                ))
            }
            audit(result, environment, taskID: draft.id)
            changed = true
        }
        // It logs a save that fails. The change stays in the context, which
        // the next save writes.
        if changed, let modelContext = workspace.modelContext {
            WorkspacePersistenceCoordinator.saveAndAutoExport(
                workspace: workspace, modelContext: modelContext, taskID: draft?.id, auditFields: ["operation": result]
            )
        }
        return changed
    }

    private static func audit(_ result: String, _ environment: WorkspaceExecutionEnvironment, taskID: UUID?) {
        AppLogger.audit(.executionEnvironmentChanged, category: "ExecutionEnvironment", taskID: taskID, fields: [
            "result": result, "environment": environment.kind.rawValue, "environment_id": environment.id,
            "scope": taskID == nil ? "workspace" : "draft"
        ])
    }
}
