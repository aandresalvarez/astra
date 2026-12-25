import Foundation
import ASTRACore
import ASTRAModels
import ASTRAPersistence

/// The folder that holds the small programs ASTRA writes for one task's runs:
/// `astra-browser`, the `ssh` wrapper and `astra-workspace-job`. It goes first
/// on the provider's `PATH`, and the provider runs on the Mac, so whoever can
/// write here chooses what the Mac runs next.
///
/// It lies in ASTRA's Application Support folder, not in the task folder where
/// it was before: a container gets the task folder and the checkout writable,
/// and a command in it could replace a helper or move a parent folder aside.
/// Every writer and reader takes the path from here. No run may write any
/// folder in `protectedRoots`: `DockerExecutionPlanner` refuses a mount that
/// reaches one, and `ExecutionSandbox` denies the write in every profile.
enum TaskRuntimeHelperDirectory {
    static let folderName = "RuntimeHelpers"

    /// The folder of all tasks, one for each app channel.
    static func root(
        for channel: AppChannel = .current,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        folderName: String = folderName
    ) -> URL {
        AppChannelStoragePaths.applicationSupportDirectory(for: channel, environment: environment)
            .appendingPathComponent(folderName, isDirectory: true)
    }

    /// The root this process uses. The test binary resolves Application
    /// Support to the production folder, so a test run gets one of its own.
    static let currentRoot = processRoot(folderName: folderName)

    static func processRoot(folderName: String) -> URL {
        guard AppLogger.isRunningTests else { return root(folderName: folderName) }
        return FileManager.default.temporaryDirectory
            .appendingPathComponent("AstraTests", isDirectory: true)
            .appendingPathComponent(
                "\(folderName)-\(ProcessInfo.processInfo.processIdentifier)-\(UUID().uuidString)", isDirectory: true
            )
    }

    /// The helpers of every channel: a run of one must not choose what the
    /// other runs on this Mac.
    static let protectedRoots = rootsOfEveryChannel(folderName: folderName, currentRoot: currentRoot)

    static func rootsOfEveryChannel(folderName: String, currentRoot: URL) -> [String] {
        let environments = [ProcessInfo.processInfo.environment, [:]]
        let roots = AppChannel.allCases.flatMap { channel in
            environments.map { root(for: channel, environment: $0, folderName: folderName).path }
        }
        return Array(Set(roots + [currentRoot.path])).sorted()
    }

    /// Nil for a task with no folder of its own, which gets no helpers.
    @MainActor
    static func path(for task: AgentTask) -> String? {
        path(taskID: task.id, taskFolder: TaskWorkspaceAccess(task: task).taskFolder)
    }

    /// A copied workspace keeps its tasks' ids, so the task folder is part of
    /// the name: two copies that run at once must not share helpers.
    static func path(taskID: UUID, taskFolder: String, root: URL = currentRoot) -> String? {
        let folder = WorkspacePathPresentation.standardizedPath(taskFolder)
        guard !folder.isEmpty else { return nil }
        let digest = WorkspaceContainerSpecification.digest([folder]).prefix(12)
        return root.appendingPathComponent("\(taskID.uuidString)-\(digest)", isDirectory: true).path
    }

    /// Creates `directory` for this user only.
    static func create(_ directory: String, fileManager: FileManager = .default) throws {
        try fileManager.createDirectory(
            atPath: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
        )
        try fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory)
    }

    /// Writes one helper, unless it already says exactly this.
    static func write(_ script: String, to path: String, fileManager: FileManager = .default) throws {
        let directory = (path as NSString).deletingLastPathComponent
        try create(directory, fileManager: fileManager)
        let existing = try? HostFileAccessBroker(fileManager: fileManager).readString(
            at: URL(fileURLWithPath: path), encoding: .utf8,
            intent: .astraManagedStorage(root: URL(fileURLWithPath: directory, isDirectory: true))
        )
        if existing != script { try script.write(toFile: path, atomically: true, encoding: .utf8) }
        try fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path)
    }

    // MARK: - Boundaries

    /// Whether a container given `hostPath` would see the helpers of any task,
    /// or could decide where the Mac finds them.
    static func isReached(byMountOf hostPath: String, roots: [String] = protectedRoots) -> Bool {
        roots.contains { ContainerCredentialLaunchGate.reaches(hostPath, $0) }
    }

    /// What no run may write to keep the helpers in `root` safe: the root, or
    /// the whole folder of a channel that is not there yet, which a run could
    /// otherwise make a link to a folder of its own.
    static func folderDeniedToRuns(for root: String) -> String {
        let channel = (root as NSString).deletingLastPathComponent
        return FileManager.default.fileExists(atPath: channel) ? root : channel
    }

    /// The task's folder when `environment` offers it to a run on `PATH`.
    static func offered(in environment: [String: String], root: URL = currentRoot) -> [String] {
        (environment["PATH"] ?? "").components(separatedBy: ":").filter { $0.hasPrefix(root.path + "/") }
    }

    // MARK: - Removal

    /// For deleted tasks, once the deletion is saved.
    @MainActor
    static func discard(_ directories: [String], use: (UUID) -> WorkspaceContainerCleanup.TaskUse) {
        remove(directories.filter { hasNoTask(($0 as NSString).lastPathComponent, use: use) })
    }

    /// Whether no task has the id in this folder's name. A duplicated
    /// workspace's tasks keep their ids and can use the same folder, so one
    /// that is still there keeps it, and so does a store that did not say.
    @MainActor
    private static func hasNoTask(_ name: String, use: (UUID) -> WorkspaceContainerCleanup.TaskUse) -> Bool {
        UUID(uuidString: String(name.prefix(36))).map { use($0) == .missing } ?? false
    }

    static func remove(_ directories: [String], fileManager: FileManager = .default) {
        for directory in directories where fileManager.fileExists(atPath: directory) {
            do {
                try fileManager.removeItem(atPath: directory)
            } catch {
                AppLogger.audit(.workerEnvironmentInjected, category: "Worker", fields: [
                    "source": "runtime_helpers", "result": "removal_failed", "error": error.localizedDescription
                ], level: .warning)
            }
        }
    }

    /// Removes the folders of tasks that no longer exist, at launch: a quit
    /// between a deletion and its cleanup leaves one behind, and the store's
    /// own maintenance deletes tasks too.
    @MainActor
    static func sweep(root: URL = currentRoot, use: (UUID) -> WorkspaceContainerCleanup.TaskUse) {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
        discard(names.map { root.appendingPathComponent($0, isDirectory: true).path }, use: use)
    }
}

extension AgentRuntimeProcessLaunchPlan {
    /// Lets the sandboxed run read and execute the helpers on its `PATH`.
    /// `ExecutionSandbox` keeps every run from writing them.
    func readingRuntimeHelpers() -> AgentRuntimeProcessLaunchPlan {
        addingSandboxReadablePaths(TaskRuntimeHelperDirectory.offered(in: environment))
    }
}
