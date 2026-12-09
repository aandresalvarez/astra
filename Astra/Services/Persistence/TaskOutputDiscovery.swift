import Foundation
import os
import ASTRAModels
import ASTRACore

public struct TaskOutputDiscoveredFile: Hashable, Sendable {
    public init(path: String, relativePath: String, type: String, modifiedAt: Date? = nil) {
        self.path = path
        self.relativePath = relativePath
        self.type = type
        self.modifiedAt = modifiedAt
    }

    public var path: String
    public var relativePath: String
    public var type: String
    public var modifiedAt: Date?

    public var kind: ArtifactKind {
        ArtifactKind(rawValue: type)
    }
}

public enum TaskOutputDiscovery {
    @MainActor
    public static func files(for task: AgentTask, fileManager: FileManager = .default) -> [TaskOutputDiscoveredFile] {
        files(in: TaskWorkspaceAccess(task: task).taskFolder, fileManager: fileManager)
    }

    @MainActor
    public static func files(
        for task: AgentTask,
        run: TaskRun?,
        workspacePath: String? = nil,
        fileManager: FileManager = .default
    ) -> [TaskOutputDiscoveredFile] {
        var discovered = files(for: task, fileManager: fileManager)
        guard let run else { return discovered }

        var seen = Set(discovered.map { URL(fileURLWithPath: $0.path).standardizedFileURL.path })
        let taskAccess = TaskWorkspaceAccess(task: task)
        let executionPath = workspacePath ?? taskAccess.effectiveWorkspacePath

        // Resolved once for the loop: `discoveredRunFile` compares each path
        // against both roots in standardized *and* symlink-resolved form, and
        // re-resolving the roots per file change is pure repetition.
        let roots = RunFileRoots(taskFolder: taskAccess.taskFolder, workspacePath: executionPath)
        for change in run.fileChanges {
            guard let path = resolvedChangePath(change, workspacePath: executionPath, taskFolder: taskAccess.taskFolder),
                  let file = discoveredRunFile(
                path: path,
                roots: roots,
                fileManager: fileManager
            ) else { continue }
            guard seen.insert(URL(fileURLWithPath: file.path).standardizedFileURL.path).inserted else { continue }
            discovered.append(file)
        }
        let workspaceFiles = TaskOutputWorkspaceDiscovery.filesChangedDuringRun(
            workspacePath: executionPath,
            taskFolder: taskAccess.taskFolder,
            run: run,
            fileManager: fileManager
        )
        for file in workspaceFiles {
            guard seen.insert(URL(fileURLWithPath: file.path).standardizedFileURL.path).inserted else { continue }
            discovered.append(file)
        }

        return discovered.sorted {
            $0.relativePath.localizedStandardCompare($1.relativePath) == .orderedAscending
        }
    }

    /// The absolute path a recorded change names. A tool reports paths
    /// relative to the run's working directory; a task-folder snapshot records
    /// them relative to the task folder. Left unresolved, a relative path was
    /// read against the app's own working directory and matched nothing.
    public static func resolvedChangePath(
        _ change: StoredFileChange,
        workspacePath: String,
        taskFolder: String
    ) -> String? {
        let path = change.path.replacingOccurrences(of: "\\", with: "/")
        guard !path.isEmpty else { return nil }
        if path.hasPrefix("/") { return URL(fileURLWithPath: path).standardizedFileURL.path }
        let root = change.kind.isObserved ? taskFolder : workspacePath
        guard !root.isEmpty else { return nil }
        return URL(fileURLWithPath: root, isDirectory: true)
            .appendingPathComponent(path)
            .standardizedFileURL
            .path
    }

    @MainActor
    public static func filesAsync(for task: AgentTask, fileManager: FileManager = .default) async -> [TaskOutputDiscoveredFile] {
        await filesAsync(in: TaskWorkspaceAccess(task: task).taskFolder, fileManager: fileManager)
    }

    public static func filesAsync(in taskFolder: String, fileManager: FileManager = .default) async -> [TaskOutputDiscoveredFile] {
        await Task.detached(priority: .utility) {
            files(in: taskFolder, fileManager: fileManager)
        }.value
    }

    public struct Preparation: Sendable {
        public let files: [TaskOutputDiscoveredFile]
        /// The same scan with every per-path answer the context derive asks
        /// for, when the caller named the workspace and the paths to settle.
        /// Nil from the plain `prepareAsync(in:)`.
        public var observation: TaskOutputObservation? = nil
        /// The folder that was scanned. `files` are absolute paths inside it,
        /// so they describe the task only while this is still its folder.
        public var taskFolder: String? = nil
        /// The real walk the scan read, for the readers that record from it
        /// later; see `reading`.
        public var freshWalk: TaskFolderInventory.FreshWalk? = nil
        public let requestedAt: UInt64
        public let startedAt: UInt64
        public let finishedAt: UInt64

        /// Runs `body` reading the folder as the scan did: from its real walk,
        /// never the list kept from file events. A reader that derives again
        /// (no observation, or one dropped as stale) stays off that list too.
        public func reading<T>(_ body: () throws -> T) rethrows -> T {
            guard let freshWalk else { return try body() }
            return try TaskFolderInventory.whileReading(freshWalk, body)
        }

        /// No files, scanned nowhere: for a task gone before its scan.
        public static func empty() -> Preparation {
            let now = DispatchTime.now().uptimeNanoseconds
            return Preparation(files: [], requestedAt: now, startedAt: now, finishedAt: now)
        }

        public func phaseMilliseconds(resumedAt: UInt64) -> [String: Double] {
            ["output_discovery_queue": Double(startedAt - requestedAt) / 1_000_000,
             "output_discovery_io": Double(finishedAt - startedAt) / 1_000_000,
             "output_discovery_resume": Double(max(finishedAt, resumedAt) - finishedAt) / 1_000_000]
        }
    }

    public static func prepareAsync(in taskFolder: String) async -> Preparation {
        let requestedAt = DispatchTime.now().uptimeNanoseconds
        let fresh = TaskFolderInventory.currentFreshWalk
        return await Task.detached(priority: .utility) {
            let startedAt = DispatchTime.now().uptimeNanoseconds
            let listed = fresh.map { fresh in TaskFolderInventory.whileReading(fresh) { files(in: taskFolder) } }
                ?? files(in: taskFolder)
            var preparation = Preparation(files: listed, requestedAt: requestedAt, startedAt: startedAt,
                finishedAt: DispatchTime.now().uptimeNanoseconds)
            preparation.taskFolder = taskFolder
            return preparation
        }.value
    }

    /// `prepareAsync(in:)` that also settles what the context derive asks
    /// about `candidatePaths` and about the files it finds, so the main actor
    /// can refresh the task's context without touching the folder again.
    public static func prepareAsync(
        in taskFolder: String,
        workspacePath: String,
        candidatePaths: [String]
    ) async -> Preparation {
        let requestedAt = DispatchTime.now().uptimeNanoseconds
        // A detached task does not inherit the caller's fresh walk.
        let fresh = TaskFolderInventory.currentFreshWalk
        return await Task.detached(priority: .utility) {
            guard let fresh else { return prepare(taskFolder, workspacePath, candidatePaths, requestedAt) }
            return TaskFolderInventory.whileReading(fresh) { prepare(taskFolder, workspacePath, candidatePaths, requestedAt) }
        }.value
    }

    private static func prepare(
        _ taskFolder: String, _ workspacePath: String, _ candidatePaths: [String], _ requestedAt: UInt64
    ) -> Preparation {
        let startedAt = DispatchTime.now().uptimeNanoseconds
        // The derive also filters the paths `current_state.json` already
        // remembers, and those can name a file that neither the model nor
        // the folder still does. Read here, as the off-actor refresh does,
        // or each one is a lookup back on the main actor.
        let remembered: [String] = taskFolder.isEmpty
            ? []
            : TaskContextStateManager.loadResult(taskFolder: taskFolder).state?.filesChanged ?? []
        let observation = TaskOutputObservation.observe(
            taskFolder: taskFolder,
            workspacePath: workspacePath,
            paths: candidatePaths + remembered
        )
        let discovered = observation?.discoveredFiles ?? files(in: taskFolder)
        var preparation = Preparation(files: discovered, requestedAt: requestedAt, startedAt: startedAt,
            finishedAt: DispatchTime.now().uptimeNanoseconds)
        preparation.observation = observation
        preparation.taskFolder = taskFolder
        return preparation
    }

    public static func files(in taskFolder: String, fileManager: FileManager = .default) -> [TaskOutputDiscoveredFile] {
        files(in: taskFolder, fileManager: fileManager, isCancelled: { false }) ?? []
    }

    /// `files(in:)` that polls `isCancelled` per entry and returns nil once it
    /// says so, for a caller that will discard a cancelled result anyway.
    public static func files(
        in taskFolder: String,
        fileManager: FileManager = .default,
        isCancelled: () -> Bool
    ) -> [TaskOutputDiscoveredFile]? {
        walk(in: taskFolder, fileManager: fileManager, isCancelled: isCancelled)?.files
    }

    /// What `files(in:isCancelled:)` finds, and which of those files the walk
    /// settled from the directory listing: each such path is standardized,
    /// resolved, displayable and present, so a caller asking those questions
    /// about it already has the answers.
    public struct Walk: Sendable {
        public let files: [TaskOutputDiscoveredFile]
        public let verifiedPaths: Set<String>
    }

    /// A real walk of `taskFolder` off the calling actor, with this file list
    /// derived from it there too, for a reader whose answer reaches the model
    /// or is recorded. Read inside `TaskFolderInventory.whileReading`.
    public static func freshWalk(
        of taskFolder: String, isCancelled: @escaping @Sendable () -> Bool = { false }
    ) async -> TaskFolderInventory.FreshWalk {
        // The state is stamped before the walk: a save during it means the
        // walk may be older than what was saved, so walk again. Three times
        // overtaken, the reader gets an empty walk and walks for itself.
        for _ in 0..<3 {
            let stamp = TaskContextStateManager.StateFileStamp(taskFolder: taskFolder)
            let fresh = await TaskFolderInventory.shared.freshWalk(of: taskFolder, isCancelled: isCancelled) {
                _ = walk(in: taskFolder, isCancelled: isCancelled)
            }
            fresh.stamp(stamp, taskFolder: taskFolder)
            if fresh.isCurrent || Task.isCancelled || isCancelled() { return fresh }
        }
        return TaskFolderInventory.FreshWalk()
    }

    /// `walk` itself while no save of the task's state has overtaken it,
    /// else a new `freshWalk`; for a reader that suspended since the walk.
    public static func current(
        _ walk: TaskFolderInventory.FreshWalk, of taskFolder: String,
        isCancelled: @escaping @Sendable () -> Bool = { false }
    ) async -> TaskFolderInventory.FreshWalk {
        walk.isCurrent ? walk : await freshWalk(of: taskFolder, isCancelled: isCancelled)
    }

    public static func walk(
        in taskFolder: String,
        fileManager: FileManager = .default,
        isCancelled: () -> Bool
    ) -> Walk? {
        guard !taskFolder.isEmpty else { return Walk(files: [], verifiedPaths: []) }
        let folderURL = URL(fileURLWithPath: taskFolder)
        let folderPath = folderURL.standardizedFileURL.path
        let resolvedFolderPath = folderURL.resolvingSymlinksInPath().standardizedFileURL.path
        guard fileManager.fileExists(atPath: folderPath) else { return Walk(files: [], verifiedPaths: []) }

        #if DEBUG
        walkCountsForTesting.withLock { counts in
            if let count = counts[folderPath] { counts[folderPath] = count + 1 }
        }
        #endif
        // The inventory answers from memory while the folder is watched and
        // unchanged, and walks otherwise; same entries either way. It also
        // keeps this derivation (classify and sort every path, over a second
        // on a 30,000-file folder) until the folder changes.
        return TaskFolderInventory.shared.derived(
            in: folderPath,
            fileManager: fileManager,
            // The sort below is locale-aware.
            key: "TaskOutputDiscovery.walk|\(folderPath)|\(resolvedFolderPath)|\(Locale.current.identifier)",
            isCancelled: isCancelled
        ) { entries in
            var discovered: [TaskOutputDiscoveredFile] = []
            var verifiedPaths = Set<String>()
            for entry in entries {
                guard !isCancelled() else { return nil }
                if entry.isVerified {
                    guard let file = walkedFile(entry, taskFolderPath: folderPath, resolvedTaskFolderPath: resolvedFolderPath)
                    else { continue }
                    discovered.append(file)
                    verifiedPaths.insert(file.path)
                } else if let file = discoveredFile(
                    path: entry.path,
                    taskFolderPath: folderPath,
                    resolvedTaskFolderPath: resolvedFolderPath,
                    fileManager: fileManager
                ) {
                    discovered.append(file)
                }
            }
            let files = discovered.sorted { lhs, rhs in
                lhs.relativePath.localizedStandardCompare(rhs.relativePath) == .orderedAscending
            }
            return Walk(files: files, verifiedPaths: verifiedPaths)
        }
    }

    #if DEBUG
    /// Walks of a folder, whoever asked for them and on whichever thread, for
    /// the folders a test is counting. Per folder, so suites that run in
    /// parallel never see each other's walks.
    private static let walkCountsForTesting = OSAllocatedUnfairLock<[String: Int]>(initialState: [:])

    private static func walkCountKey(_ taskFolder: String) -> String {
        URL(fileURLWithPath: taskFolder).standardizedFileURL.path
    }

    /// Starts, or restarts, the count for `taskFolder` at zero.
    static func countWalksForTesting(in taskFolder: String) {
        let key = walkCountKey(taskFolder)
        walkCountsForTesting.withLock { $0[key] = 0 }
    }

    static func walkCountForTesting(in taskFolder: String) -> Int {
        let key = walkCountKey(taskFolder)
        return walkCountsForTesting.withLock { $0[key] ?? 0 }
    }

    static func stopCountingWalksForTesting(in taskFolder: String) {
        let key = walkCountKey(taskFolder)
        walkCountsForTesting.withLock { $0[key] = nil }
    }
    #endif

    public static func filesChanged(during run: TaskRun, from files: [TaskOutputDiscoveredFile]) -> [TaskOutputDiscoveredFile] {
        let lowerBound = run.startedAt.addingTimeInterval(-2)
        let upperBound = (run.completedAt ?? Date()).addingTimeInterval(2)
        return files.filter { file in
            guard let modifiedAt = file.modifiedAt else { return false }
            return modifiedAt >= lowerBound && modifiedAt <= upperBound
        }
    }

    /// `discoveredFile` for an entry the walk verified. Its path is already
    /// standardized and resolved and names something that is not a
    /// directory, so of `discoveredFile`'s checks only the string ones are
    /// left, made the same way, and the walk's modification date stands in
    /// for the attribute read.
    private static func walkedFile(
        _ entry: TaskGeneratedFileEntry,
        taskFolderPath: String,
        resolvedTaskFolderPath: String
    ) -> TaskOutputDiscoveredFile? {
        let path = entry.path
        guard path == taskFolderPath || path.hasPrefix(taskFolderPath + "/"),
              let relative = TaskOutputArtifactPathPolicy.displayableUserArtifactRelativePath(
                String(path.dropFirst(taskFolderPath.count)),
                context: .taskFolder
              ),
              path == resolvedTaskFolderPath || path.hasPrefix(resolvedTaskFolderPath + "/") else {
            return nil
        }
        return TaskOutputDiscoveredFile(
            path: path,
            relativePath: relative,
            type: ArtifactKind.forPath(path).rawValue,
            modifiedAt: entry.modifiedAt
        )
    }

    /// The entry the walk of a task folder lists for `path`, checked for
    /// that path alone with the walk's own classification and checks; nil
    /// when the walk would not list it. Only for a path reached without a
    /// link below the folder, since the walk may list a linked file under
    /// another name. The folder is spelled as the walk spells it:
    /// standardized, and resolved then standardized.
    static func listedFile(
        atPath path: String,
        taskFolder: String,
        resolvedTaskFolder: String,
        fileManager: FileManager = .default
    ) -> TaskOutputDiscoveredFile? {
        guard let file = discoveredFile(
            path: path,
            taskFolderPath: taskFolder,
            resolvedTaskFolderPath: resolvedTaskFolder,
            fileManager: fileManager
        ) else { return nil }
        let resolved = URL(fileURLWithPath: file.path).resolvingSymlinksInPath().standardizedFileURL.path
        guard resolved == resolvedTaskFolder + file.path.dropFirst(taskFolder.count) else { return nil }
        return file
    }

    private static func discoveredFile(
        path: String,
        taskFolderPath: String,
        resolvedTaskFolderPath: String,
        fileManager: FileManager
    ) -> TaskOutputDiscoveredFile? {
        let url = URL(fileURLWithPath: path)
        let standardizedPath = url.standardizedFileURL.path
        guard standardizedPath == taskFolderPath || standardizedPath.hasPrefix(taskFolderPath + "/") else {
            return nil
        }

        // Classify first: the visibility test is string work, and the three
        // checks below it are a stat, a symlink resolve, and an attribute read.
        // Paying those for a path that is about to be discarded is the whole
        // cost of a folder full of generated files.
        guard let relative = TaskOutputArtifactPathPolicy.displayableUserArtifactRelativePath(
            String(standardizedPath.dropFirst(taskFolderPath.count)),
            context: .taskFolder
        ) else {
            return nil
        }

        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: path, isDirectory: &isDirectory),
              !isDirectory.boolValue else {
            return nil
        }

        let resolvedPath = url.resolvingSymlinksInPath().standardizedFileURL.path
        guard resolvedPath == resolvedTaskFolderPath || resolvedPath.hasPrefix(resolvedTaskFolderPath + "/") else {
            return nil
        }

        let attrs = try? fileManager.attributesOfItem(atPath: standardizedPath)
        return TaskOutputDiscoveredFile(
            path: standardizedPath,
            relativePath: relative,
            type: ArtifactKind.forPath(standardizedPath).rawValue,
            modifiedAt: attrs?[.modificationDate] as? Date
        )
    }

    /// The task folder and workspace roots a run's file changes are matched
    /// against, each resolved once for the whole run.
    private struct RunFileRoots {
        let candidates: [(root: TaskOutputArtifactPathPolicy.ResolvedRoot, context: TaskOutputArtifactPathPolicy.RelativePathContext)]

        init(taskFolder: String, workspacePath: String) {
            candidates = [
                (.init(taskFolder), .taskFolder),
                (.init(workspacePath), .workspace)
            ].filter { !$0.0.isEmpty }
        }
    }

    private static func discoveredRunFile(
        path: String,
        roots: RunFileRoots,
        fileManager: FileManager
    ) -> TaskOutputDiscoveredFile? {
        let url = URL(fileURLWithPath: path)
        let standardizedPath = url.standardizedFileURL.path
        let resolvedPath = url.resolvingSymlinksInPath().standardizedFileURL.path

        guard let match = matchedRoot(
            standardizedPath: standardizedPath,
            resolvedPath: resolvedPath,
            roots: roots
        ) else {
            return nil
        }

        let rootPath = match.root
        guard let relative = TaskOutputArtifactPathPolicy.displayableUserArtifactRelativePath(
            String(standardizedPath.dropFirst(rootPath.count)),
            context: match.context
        ) else {
            return nil
        }

        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: standardizedPath, isDirectory: &isDirectory),
              !isDirectory.boolValue else {
            return nil
        }

        let attrs = try? fileManager.attributesOfItem(atPath: standardizedPath)
        return TaskOutputDiscoveredFile(
            path: standardizedPath,
            relativePath: relative,
            type: ArtifactKind.forPath(standardizedPath).rawValue,
            modifiedAt: attrs?[.modificationDate] as? Date
        )
    }

    private static func matchedRoot(
        standardizedPath: String,
        resolvedPath: String,
        roots: RunFileRoots
    ) -> (root: String, context: TaskOutputArtifactPathPolicy.RelativePathContext)? {
        for (root, context) in roots.candidates {
            if (standardizedPath == root.standardized || standardizedPath.hasPrefix(root.standardized + "/")) &&
                (resolvedPath == root.resolved || resolvedPath.hasPrefix(root.resolved + "/")) {
                return (root.standardized, context)
            }
        }
        return nil
    }
}
