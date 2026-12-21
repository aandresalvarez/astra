import Foundation
import ASTRACore
import ASTRAModels
import ASTRAPersistence

/// Where a project's definition puts the task's folders.
///
/// A definition describes the folder it was found in, and names the path that
/// folder has in the container. Often that folder is the task's checkout and
/// there is nothing to decide. It is not when the workspace has several
/// folders, or when the task works in a repository inside the folder.
struct ContainerDefinitionMountLayout: Equatable {
    static let separateCheckoutPath = "/mnt/astra/checkout"

    /// Where the task's checkout goes.
    var checkoutContainerPath: String
    /// The definition's folder, when it needs a mount of its own.
    var definitionFolder: String?
    var isDefinitionFolderReadOnly = false

    /// `nil` when the definition describes the checkout itself, or when its
    /// folder is no longer one of the task's: the checkout then takes the
    /// definition's path.
    static func resolve(
        environment: WorkspaceExecutionEnvironment,
        currentDirectory: String,
        taskAccess: TaskWorkspaceAccess
    ) -> ContainerDefinitionMountLayout? {
        guard environment.isProjectDefinition, let source = environment.sourcePath else { return nil }
        let path = environment.containerWorkingDirectory
        let folder = identity(source)
        // A task's worktree stands in for its source repository, so the
        // definition is compared with the repository, not with the worktree.
        let binding = taskAccess.worktreeBinding
        let origin = identity(binding?.repositoryPath ?? currentDirectory)
        guard folder != origin, folder != identity(currentDirectory) else { return nil }

        let readOnly = taskAccess.runtimeReadOnlyWorkspacePaths
        let reachable = taskAccess.runtimeWritablePaths + readOnly
        func reachableFolder(_ candidate: String) -> String? { reachable.first { identity($0) == candidate } }
        func layout(checkoutAt checkoutPath: String, folder: String) -> ContainerDefinitionMountLayout {
            ContainerDefinitionMountLayout(
                checkoutContainerPath: checkoutPath, definitionFolder: folder,
                isDefinitionFolderReadOnly: readOnly.contains { identity($0) == identity(folder) }
            )
        }

        if folder.hasPrefix(origin + "/") {
            // A folder inside the source repository is inside the worktree
            // too; that copy is the one the task works on.
            let inCheckout = binding == nil
                ? folder : identity(currentDirectory) + folder.dropFirst(origin.count)
            guard let mounted = reachableFolder(inCheckout) ?? reachableFolder(folder) else { return nil }
            return layout(checkoutAt: separateCheckoutPath, folder: mounted)
        }
        // Another checkout of the repository the task works in, such as the one
        // a worktree was made from: the task's own checkout takes its place.
        guard !taskAccess.replacedSourceCheckoutPaths.contains(where: { identity($0) == folder }) else { return nil }
        guard let mounted = reachableFolder(folder) else { return nil }
        if origin.hasPrefix(folder + "/") {
            // The checkout keeps its place inside the folder.
            return layout(checkoutAt: path + origin.dropFirst(folder.count), folder: mounted)
        }
        return layout(checkoutAt: separateCheckoutPath, folder: mounted)
    }

    private static func identity(_ path: String) -> String {
        ExecutionSandbox.canonicalize(path) ?? WorkspacePathPresentation.standardizedPath(path)
    }
}

extension TaskWorkspaceAccess {
    /// Whether the worktree cannot be mounted at a path because Git's shared
    /// directory is mounted there, at its Mac path. A definition that asks for
    /// `${localWorkspaceFolder}` names the source checkout, whose `.git` is that
    /// directory: it would land on the worktree's own `.git`, which is a file,
    /// and Docker would not start the container.
    func gitMetadataOccupies(containerPath: String) -> Bool {
        runtimeWorktreeGitMetadataPaths.map(WorkspacePathPresentation.standardizedPath).contains {
            $0 == containerPath || $0.hasPrefix(containerPath + "/") || containerPath.hasPrefix($0 + "/")
        }
    }
}
