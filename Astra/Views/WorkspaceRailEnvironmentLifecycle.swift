import SwiftData
import ASTRAModels
import ASTRACore

/// What a look at the repository and at the containers of a task depends on.
/// When one of these values changes, the details of the task look again.
enum WorkspaceRailEnvironmentLifecycle {
    static func needsContainerRows(workspaceHasContainers: Bool, task: AgentTask) -> Bool {
        workspaceHasContainers || ExecutionEnvironmentStore.decode(task.executionEnvironmentSnapshotJSON).isContainerized
    }

    struct RepositoryContext: Equatable {
        let workspaceOwner: PersistentIdentifier
        let taskOwner: PersistentIdentifier
        let primaryPath: String
        let additionalPaths: [String]
        let activeWorkingPath: String?
        let executionRootPath: String?

        init(workspace: Workspace, task: AgentTask) {
            workspaceOwner = workspace.persistentModelID
            taskOwner = task.persistentModelID
            primaryPath = workspace.primaryPath
            additionalPaths = workspace.additionalPaths
            activeWorkingPath = workspace.activeWorkingPath
            executionRootPath = task.executionRootPath
        }
    }

    struct ContainerContext: Equatable {
        let repository: RepositoryContext
        let taskStatus: String
        let taskEnvironment: String?
        let workspaceEnvironment: String?

        init(workspace: Workspace, task: AgentTask) {
            repository = RepositoryContext(workspace: workspace, task: task)
            taskStatus = task.status.rawValue
            taskEnvironment = task.executionEnvironmentSnapshotJSON
            workspaceEnvironment = workspace.activeExecutionEnvironmentJSON
        }
    }
}
