import Foundation
import ASTRACore
import ASTRAModels
import ASTRAPersistence
import WorkspaceToolSupport

/// The `DOCKER_CONFIG` folder of a task's runs. Docker takes the programs in
/// `cli-plugins/` and the credential helper it starts from here, and it runs
/// them on the Mac, so a container must not be able to write it.
///
/// It lies beside the helpers of `TaskRuntimeHelperDirectory` and follows the
/// same rules, but in a folder of its own: a sandboxed provider starts the
/// Docker client itself and needs to write here, and it must not write there.
enum TaskDockerClientDirectory {
    static let folderName = "DockerClients"

    static func root(
        for channel: AppChannel = .current,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL {
        TaskRuntimeHelperDirectory.root(for: channel, environment: environment, folderName: folderName)
    }

    static let currentRoot = TaskRuntimeHelperDirectory.processRoot(folderName: folderName)

    /// Those of every channel, as for the helpers.
    static let protectedRoots = TaskRuntimeHelperDirectory.rootsOfEveryChannel(folderName: folderName, currentRoot: currentRoot)

    /// Whether `path` is the folder of one run, `<task>/<run>`, which is all a
    /// run that starts Docker itself is given.
    static func isRunFolder(_ path: String, root: String) -> Bool {
        path.hasPrefix(root + "/") && path.dropFirst(root.count + 1).split(separator: "/", omittingEmptySubsequences: false).count == 2
    }

    /// Nil for a task with no folder of its own.
    static func path(for task: AgentTask) -> String? {
        TaskRuntimeHelperDirectory.path(
            taskID: task.id, taskFolder: TaskWorkspaceAccess(task: task).taskFolder, root: currentRoot
        )
    }

    /// The folder of one run, with ASTRA's settings in it whatever it held.
    /// Nil when it could not be made, and then nothing older is used instead.
    static func prepare(for task: AgentTask, runID: UUID?) -> String? {
        guard let taskDirectory = path(for: task) else { return nil }
        let directory = URL(fileURLWithPath: taskDirectory, isDirectory: true)
            .appendingPathComponent(String((runID?.uuidString ?? "run").prefix(8)), isDirectory: true)
        do {
            try TaskRuntimeHelperDirectory.create(taskDirectory)
            try DockerClientSettings.write(in: directory.path)
            return directory.path
        } catch {
            AppLogger.audit(.workerBlocked, category: "Worker", taskID: task.id, fields: [
                "reason": "docker_client_config_prepare_failed",
                "run_id": runID?.uuidString ?? "",
                "path": directory.path,
                "error": error.localizedDescription
            ], level: .error)
            return nil
        }
    }
}

/// The folders ASTRA keeps for a task outside the task's own folder, because
/// the Mac runs something from them. What holds for all of them is here, so a
/// new kind is refused as a mount and removed with its task from the start.
enum TaskHostFolders {
    private static var currentRoots: [URL] { [TaskRuntimeHelperDirectory.currentRoot, TaskDockerClientDirectory.currentRoot] }

    /// Of every channel. No container sees them, and no sandboxed run writes
    /// them but for the one Docker folder it was given.
    static let protectedRoots = TaskRuntimeHelperDirectory.protectedRoots + TaskDockerClientDirectory.protectedRoots

    @MainActor
    static func paths(of tasks: [AgentTask]) -> [String] {
        tasks.flatMap { [TaskRuntimeHelperDirectory.path(for: $0), TaskDockerClientDirectory.path(for: $0)].compactMap { $0 } }
    }

    /// Whether a container given `hostPath` would see any of them.
    static func isReached(byMountOf hostPath: String) -> Bool {
        TaskRuntimeHelperDirectory.isReached(byMountOf: hostPath, roots: protectedRoots)
    }

    /// Removes, at launch, what belongs to tasks that no longer exist.
    @MainActor
    static func sweep(use: (UUID) -> WorkspaceContainerCleanup.TaskUse) {
        for root in currentRoots { TaskRuntimeHelperDirectory.sweep(root: root, use: use) }
    }
}
