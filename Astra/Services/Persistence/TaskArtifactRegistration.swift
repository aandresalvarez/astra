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

    /// What `run` wrote, up to `perRunLimit`: in the task folder, the changes
    /// it recorded and the files modified inside its window; outside it,
    /// every listed file, because discovery lists a file there only when the
    /// run recorded or changed it.
    case writtenBy(TaskRun, workspacePath: String?)
    /// The first `limit` files of a list the caller built itself, with no run
    /// to attribute them to.
    case listed(limit: Int)
}

extension TaskArtifactRegistration {
    /// The files one reconcile may register, by the path `files` gives them.
    struct Selection {
        let paths: Set<String>
        /// Files the registration covers that the ceiling left without a row.
        let overLimitFileCount: Int

        init(candidates: [TaskOutputDiscoveredFile], limit: Int) {
            let kept = candidates.prefix(max(0, limit))
            paths = Set(kept.map(\.path))
            overLimitFileCount = candidates.count - kept.count
        }
    }

    /// Chosen from the run and the listing alone, never from the rows that
    /// already exist. A settlement reconciles twice; choosing among the files
    /// still without a row would let each pass add `perRunLimit` more.
    ///
    /// Task-folder files come first. The first pass, deliverable
    /// verification, lists the folder and the workspace files the run
    /// changed; the second, finalization, lists the folder alone. With the
    /// folder first, what the second pass chooses is always part of what the
    /// first one chose.
    @MainActor
    func selection(from files: [TaskOutputDiscoveredFile], task: AgentTask) -> Selection {
        switch self {
        case .listed(let limit):
            return Selection(candidates: files, limit: limit)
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
            return Selection(candidates: named + timed + outsideFolder, limit: Self.perRunLimit)
        }
    }

    /// An order that depends on the listing alone, so both passes agree.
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
