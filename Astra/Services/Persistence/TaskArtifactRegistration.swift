import Foundation
import ASTRAModels

/// Which of the files a reconcile was shown may become `Artifact` rows.
///
/// Discovery lists the whole task folder, and the rows are the record of what
/// runs produced. Registering the listing itself let one run that wrote a
/// single file add 14,636 rows: one for every file that had reached the
/// folder since the last run that completed. Every later send then copied
/// each of those rows. Whoever needs the folder's inventory takes it from
/// discovery; the rows stay a per-run record with a fixed ceiling.
public enum TaskArtifactRegistration {
    /// The most rows one run adds through reconciliation. Chosen to match the
    /// ceiling `TaskFolderRunSnapshot` puts on the folder changes it records
    /// for a run; neither number is derived from the other.
    public static let perRunLimit = 250

    /// How long after a run's `completedAt` a new row still counts as that
    /// run's. Finalization indexes a run's outputs just after it sets
    /// `completedAt`. The files-by-turn ledger shows a row that lands later
    /// under no turn, and `FolderSweepArtifactRetirement` retires such rows.
    public static let indexingGrace: TimeInterval = 10

    /// What `run` wrote: in the task folder, the changes it recorded and the
    /// files modified inside its window; outside it, every listed file,
    /// because discovery lists a file there only when the run recorded or
    /// changed it. `perRunLimit` rows for the run in all, however many times
    /// it is reconciled.
    case writtenBy(TaskRun, workspacePath: String?)
    /// A list the caller built itself, with no run to attribute it to: at
    /// most `limit` new rows per call.
    case listed(limit: Int)
}

extension TaskArtifactRegistration {
    /// The most rows this registration may hold in all.
    var limit: Int {
        switch self {
        case .writtenBy: return Self.perRunLimit
        case .listed(let limit): return max(0, limit)
        }
    }

    /// The stretch of time whose rows count against `limit`.
    ///
    /// A settlement reconciles more than once: deliverable verification, then
    /// finalization, then any recovery. The folder can change in between
    /// (validation commands run there), so a choice made again from the
    /// listing alone can admit a file the previous pass left out. The rows
    /// are the durable record of what earlier passes spent: a run's end is
    /// set before its settlement starts, so every row a reconcile adds for it
    /// is dated after that end, and the rows a provider streamed during the
    /// run are dated before it and do not use the budget up.
    ///
    /// The stretch closes where the task's next run starts: rows dated after
    /// that are the later run's, so a run settled again after later work does
    /// not find them spent against it. Its own late rows are still counted,
    /// by path: the reconcile adds one to the spend for each of the run's
    /// files that has a row dated after the stretch.
    ///
    /// Nil for a run that has not ended and for a caller's own list, whose
    /// limit then holds for one call.
    @MainActor
    func budgetWindow(task: AgentTask) -> Range<Date>? {
        switch self {
        case .listed:
            return nil
        case .writtenBy(let run, _):
            guard let end = run.completedAt else { return nil }
            var nextStart = Date.distantFuture
            for other in task.runs where other.startedAt >= end && other.startedAt < nextStart {
                nextStart = other.startedAt
            }
            return end..<nextStart
        }
    }

    /// The files this registration covers, the ones to keep first when the
    /// limit cuts the list: task-folder files the run recorded, then the
    /// newest task-folder files of its window, then the listed files outside
    /// the task folder.
    @MainActor
    func candidates(from files: [TaskOutputDiscoveredFile], task: AgentTask) -> [TaskOutputDiscoveredFile] {
        switch self {
        case .listed:
            return files
        case .writtenBy(let run, let workspacePath):
            let access = TaskWorkspaceAccess(task: task)
            let taskFolder = access.taskFolder
            let folderPrefixes = Self.folderPrefixes(taskFolder)
            let recorded = Self.recordedPaths(
                of: run,
                workspacePath: workspacePath ?? access.effectiveWorkspacePath,
                taskFolder: taskFolder
            )
            let inRunWindow = Set(TaskOutputDiscovery.filesChanged(during: run, from: files).map(\.path))
            // Recorded changes before dated ones: a copy or an extraction
            // that keeps the original dates is still the run's own output.
            var named: [TaskOutputDiscoveredFile] = []
            var timed: [TaskOutputDiscoveredFile] = []
            var outsideFolder: [TaskOutputDiscoveredFile] = []
            for file in files {
                guard folderPrefixes.contains(where: { file.path.hasPrefix($0) }) else {
                    outsideFolder.append(file)
                    continue
                }
                if recorded.contains(file.path) {
                    named.append(file)
                } else if inRunWindow.contains(file.path) {
                    timed.append(file)
                }
            }
            timed.sort(by: Self.newestFirst)
            outsideFolder.sort(by: Self.newestFirst)
            return named + timed + outsideFolder
        }
    }

    /// Newest first, then by path, so equal dates do not leave the cut to chance.
    private static func newestFirst(_ lhs: TaskOutputDiscoveredFile, _ rhs: TaskOutputDiscoveredFile) -> Bool {
        let lhsDate = lhs.modifiedAt ?? .distantPast
        let rhsDate = rhs.modifiedAt ?? .distantPast
        return lhsDate == rhsDate ? lhs.path < rhs.path : lhsDate > rhsDate
    }

    /// The task folder as a path prefix, in the two spellings a listing uses.
    private static func folderPrefixes(_ taskFolder: String) -> [String] {
        guard !taskFolder.isEmpty else { return [] }
        let url = URL(fileURLWithPath: taskFolder, isDirectory: true)
        let spellings: Set<String> = [
            url.standardizedFileURL.path,
            url.resolvingSymlinksInPath().standardizedFileURL.path
        ]
        return spellings.map { $0.hasSuffix("/") ? $0 : $0 + "/" }
    }

    /// Every path `run` recorded, spelled both ways a listing can spell it:
    /// standardized, as a recorded change is discovered, and with symlinks
    /// resolved, as the folder walk reports its entries. Resolving the
    /// recorded paths costs one lookup per change; resolving the listing
    /// would cost one per file in the folder.
    private static func recordedPaths(of run: TaskRun, workspacePath: String, taskFolder: String) -> Set<String> {
        var paths = Set<String>()
        for change in run.allFileChanges {
            guard let path = TaskOutputDiscovery.resolvedChangePath(
                change,
                workspacePath: workspacePath,
                taskFolder: taskFolder
            ), paths.insert(path).inserted else { continue }
            paths.insert(URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path)
        }
        return paths
    }
}
