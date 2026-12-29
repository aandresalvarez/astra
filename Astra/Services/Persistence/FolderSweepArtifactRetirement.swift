import Foundation
import SwiftData
import ASTRAModels
import ASTRACore

/// Retires `Artifact` rows that a reconcile added from the task folder's
/// listing late or in bulk. Only the row goes; the file on disk is never
/// touched.
///
/// Before the per-run bound (`TaskArtifactRegistration`), a reconcile
/// registered every listed file it had not seen yet. One production store
/// held about 17,000 rows that landed more than the indexing grace after
/// their run ended (mostly that run's real output, registered late), and one
/// burst of 14,383 in a single second, all given to a run that neither
/// created nor modified those files. No reader needs them: the files-by-turn
/// ledger shows the late ones under no turn and the burst under the wrong
/// one, the folder walk lists every one of their files for the Files card and
/// the capsule, and none holds saved text. Every send still copies them into
/// the launch copy, and every reconcile compares the folder against them.
///
/// A row is retired only when every row of its file in its task is
/// retirable, so the ledger, which shows a file at its first row, never moves
/// a file to another turn. A row is retirable when
/// - it holds no saved text and is the file's first version;
/// - no run of the task recorded a change to the file;
/// - the task folder's walk lists the file: it exists, is displayable, and
///   is reached without a link below the folder;
/// - and it is late or swept. Late: no run had started when it landed, or
///   it landed more than `TaskArtifactRegistration.indexingGrace` after the
///   run it follows ended, so the ledger shows it under no turn. Swept: it is one of
///   more than `TaskArtifactRegistration.perRunLimit` rows a completed run
///   got for files that run neither created nor modified, more than any run
///   may register today.
///
/// Rule-based rather than a one-time mark, like
/// `GeneratedDependencyArtifactRetirement`: a workspace import or a recovery
/// from an older mirror can bring such rows back, and the next launch retires
/// them again.
public enum FolderSweepArtifactRetirement {
    public struct Report: Equatable, Sendable {
        /// Retirable rows that landed with no run or after their run's grace.
        public var lateRows = 0
        /// Retirable rows from a completed run's sweep of files it did not
        /// write.
        public var sweptRows = 0
        /// Tasks owning at least one retirable row.
        public var taskCount = 0
        /// Rows deleted and saved (0 in a dry run).
        public var retiredRows = 0
        /// Tasks whose rows were deleted and saved.
        public var retiredTaskCount = 0
        /// Tasks left whole because a run's record of the files it changed
        /// does not read.
        public var unreadableTaskCount = 0
        /// Why the pass stopped early, if it did.
        public var failure: String?

        public var retirableRows: Int { lateRows + sweptRows }

        public init() {}
    }

    /// Startup's entry point: the pass in a context of its own, off the main
    /// actor, after `previous` (the dependency-row retirement, which detaches
    /// rows from the same tasks) has finished, followed by one audit line
    /// with counts only.
    @discardableResult
    public static func retireInBackground(
        container: ModelContainer,
        after previous: Task<GeneratedDependencyArtifactRetirement.Report, Never>? = nil
    ) -> Task<Report, Never> {
        Task.detached(priority: .utility) {
            _ = await previous?.value
            let start = DispatchTime.now().uptimeNanoseconds
            let context = ModelContext(container)
            context.autosaveEnabled = false
            let report = retire(modelContext: context)
            let elapsed = (DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
            AuditLoggingSeam.required.audit(.taskStats, category: "App", fields: [
                "operation": "folder_sweep_artifact_retirement",
                "late_rows": String(report.lateRows),
                "swept_rows": String(report.sweptRows),
                "retired_rows": String(report.retiredRows),
                "task_count": String(report.taskCount),
                "retired_task_count": String(report.retiredTaskCount),
                "unreadable_tasks": String(report.unreadableTaskCount),
                "elapsed_ms": String(elapsed),
                "result": report.failure.map { "failed:\($0)" } ?? "ok"
            ], level: report.failure == nil && report.retiredRows == 0 ? .debug : .info)
            return report
        }
    }

    /// Finds the rows and, unless `dryRun`, retires them one task at a time,
    /// saving after each task.
    ///
    /// Give it a context of its own. A failed save stops the pass and leaves
    /// that task's edits unsaved in the context, which is then discarded; the
    /// pass never rolls back, and tasks saved before the failure stay retired.
    public static func retire(modelContext: ModelContext, dryRun: Bool = false) -> Report {
        var report = Report()
        var retirable: [(owner: PersistentIdentifier, task: AgentTask, rows: [Artifact])] = []
        do {
            for (owner, entry) in try rowsByTask(modelContext: modelContext) {
                guard let chosen = try retirableRows(of: entry, owner: owner, modelContext: modelContext) else {
                    report.unreadableTaskCount += 1
                    continue
                }
                guard !chosen.rows.isEmpty else { continue }
                report.lateRows += chosen.late
                report.sweptRows += chosen.rows.count - chosen.late
                retirable.append((owner, entry.task, chosen.rows))
            }
        } catch {
            report.failure = String(describing: type(of: error))
            return report
        }
        report.taskCount = retirable.count
        guard !dryRun else { return report }

        for entry in retirable {
            do {
                try retire(entry.rows, of: entry.task, owner: entry.owner, modelContext: modelContext)
            } catch {
                report.failure = String(describing: type(of: error))
                return report
            }
            report.retiredRows += entry.rows.count
            report.retiredTaskCount += 1
        }
        return report
    }

    /// One task's rows: `plain` are a file's first version without saved
    /// text, the only rows the pass retires; `marked` are the others, whose
    /// files keep every row.
    private struct TaskRows {
        let task: AgentTask
        var plain: [Artifact] = []
        var marked: [Artifact] = []
    }

    /// Every row of the store, by task, in one fetch.
    private static func rowsByTask(modelContext: ModelContext) throws -> [PersistentIdentifier: TaskRows] {
        var descriptor = FetchDescriptor<Artifact>()
        // Every property the rule reads: an unfetched one would fault once
        // per row.
        descriptor.propertiesToFetch = [\.path, \.content, \.createdAt, \.version]
        descriptor.relationshipKeyPathsForPrefetching = [\.task]
        var byTask: [PersistentIdentifier: TaskRows] = [:]
        for row in try modelContext.fetch(descriptor) {
            guard let task = row.task else { continue }
            let isPlain = row.version == 1 && (row.content ?? "").isEmpty
            if isPlain {
                byTask[task.persistentModelID, default: TaskRows(task: task)].plain.append(row)
            } else {
                byTask[task.persistentModelID, default: TaskRows(task: task)].marked.append(row)
            }
        }
        return byTask
    }

    /// One task's retirable rows, and how many of them are late rather than
    /// swept; nil when a run's record of the files it changed does not read.
    private static func retirableRows(
        of entry: TaskRows,
        owner: PersistentIdentifier,
        modelContext: ModelContext
    ) throws -> (rows: [Artifact], late: Int)? {
        let access = TaskWorkspaceAccess(task: entry.task)
        let folder = Folder(taskFolder: access.taskFolder)
        guard !folder.path.isEmpty, !access.effectiveWorkspacePath.isEmpty else { return ([], 0) }
        // The Files listing drops every entry of a folder reached through a
        // link: the walk spells its entries resolved, and
        // `TaskOutputDiscovery.walkedFile` wants them under both spellings.
        // No row there has a listing to fall back on.
        guard folder.path == folder.resolvedPath else { return ([], 0) }
        // String work only, before any fetch or file system call: most rows
        // of most tasks stop here.
        let inFolder = entry.plain.compactMap { row in folder.key(row.path).map { (row: row, key: $0) } }
        guard !inFolder.isEmpty else { return ([], 0) }

        let runs = try modelContext.fetch(FetchDescriptor<TaskRun>(predicate: TaskOwnerPredicate.pick(
            for: owner, in: modelContext,
            indexed: TaskOwnerPredicate.runs(ownedBy: owner),
            portable: #Predicate<TaskRun> { $0.task?.persistentModelID == owner })))
        var recorded = Set<String>()
        // A relative path does not say which folder it is under: the
        // workspace, the run's working directory, or the task folder. Every
        // file of the task folder it can name keeps its rows.
        var relativeTails = Set((entry.plain + entry.marked).compactMap { Self.relativeTail($0.path) })
        var recordedRelative: [String] = []
        for run in runs {
            // A run whose record does not read may have recorded any file:
            // with no proof of which, the task keeps every row.
            guard case let .success(changes) = run.fileChangesDecodeResult else { return nil }
            for change in changes {
                if let tail = Self.relativeTail(change.path) {
                    relativeTails.insert(tail)
                    recordedRelative.append(change.path)
                }
                if let key = folder.key(change.path) { recorded.insert(key) }
                let normalized = TaskArtifactPathNormalizer.normalizedPath(
                    change.path, workspacePath: access.effectiveWorkspacePath, taskFolder: folder.path)
                if let key = folder.key(normalized) { recorded.insert(key) }
            }
        }
        // A file whose later version or saved text sits in another row keeps
        // every row.
        var keptKeys = Set(entry.marked.compactMap { folder.key($0.path) }).union(recorded)
        if !relativeTails.isEmpty {
            for (_, key) in inFolder where Self.tails(of: key).contains(where: relativeTails.contains) {
                keptKeys.insert(key)
            }
        }

        let rows = inFolder.map { Row(key: $0.key, createdAt: $0.row.createdAt) }
        let timings = runs.map { Run(startedAt: $0.startedAt, completedAt: $0.completedAt) }
        let file: (String) -> File? = { key in
            guard let listed = TaskOutputDiscovery.listedFile(
                atPath: key, taskFolder: folder.path, resolvedTaskFolder: folder.resolvedPath
            ) else { return nil }
            let created = (try? FileManager.default.attributesOfItem(atPath: key))?[.creationDate] as? Date
            return File(createdAt: created, modifiedAt: listed.modifiedAt)
        }
        var selection = select(rows: rows, runs: timings, keptKeys: keptKeys, file: file)
        // A row that stays, or a relative path a run recorded, that reaches a
        // retired file through a link names that file too, so the file keeps
        // every row. A relative path is read under every folder it may be
        // under. Resolving costs a lookup per path, paid only when something
        // would go. A retired row is reached without a link, so its key is
        // already its target.
        if !selection.retired.isEmpty {
            let going = Set(selection.retired.map { ObjectIdentifier(inFolder[$0].row) })
            let goingKeys = Set(selection.retired.map { inFolder[$0].key })
            // Every folder a run may work in (`codeWorkingDirectory` picks
            // one of them, at the cost of reading the task's events).
            let workspace = entry.task.workspace
            let roots = [access.effectiveWorkspacePath, entry.task.executionRootPath ?? "",
                         workspace?.resolvedWorkingPath ?? ""]
                + (workspace?.additionalPaths ?? []).map { ($0 as NSString).expandingTildeInPath }
                + [folder.path]
            var bases: [String] = []
            for base in roots where !base.isEmpty && !bases.contains(base) {
                bases.append(base)
            }
            let staying = (entry.plain + entry.marked).filter { !going.contains(ObjectIdentifier($0)) }
            var linked = Set<String>()
            for raw in Set(staying.map(\.path) + recordedRelative) {
                let path = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                var candidates: Set<String> = []
                if path.hasPrefix("/") {
                    candidates.insert(path)
                } else if let tail = Self.relativeTail(path) {
                    for base in bases {
                        candidates.insert(base + "/" + path)
                        candidates.insert(base + "/" + tail)
                    }
                }
                for candidate in candidates {
                    let target = URL(fileURLWithPath: candidate, isDirectory: false)
                        .resolvingSymlinksInPath().standardizedFileURL.path
                    if let key = folder.key(target), goingKeys.contains(key) {
                        linked.insert(key)
                    }
                }
            }
            if !linked.isEmpty {
                // Fewer rows can only shrink a sweep, so this selection is
                // within the first and needs no second look.
                selection = select(rows: rows, runs: timings, keptKeys: keptKeys.union(linked), file: file)
            }
        }
        return (selection.retired.map { inFolder[$0].row }, selection.late)
    }

    struct Row: Equatable {
        /// The file, as `Folder.key` spells it.
        let key: String
        let createdAt: Date
    }

    struct Run: Equatable {
        let startedAt: Date
        let completedAt: Date?
    }

    /// What the walk knows of a file it lists.
    struct File: Equatable {
        let createdAt: Date?
        let modifiedAt: Date?
    }

    /// The rule over plain values: which of `rows` (each a plain row of the
    /// task, inside its folder) are retired, by index, and how many of those
    /// are late. `file` answers nil for a file the walk does not list; it is
    /// asked only about files every other check left in.
    ///
    /// A file changed since its first row keeps its rows. A fork from a
    /// checkpoint lists a file by a row made by then, or else by the walk
    /// when the file is unchanged since the checkpoint
    /// (`TaskForkManifestService`). Unchanged since its first row, the file
    /// is listed by the walk from every checkpoint its rows covered, so no
    /// fork loses it.
    static func select(
        rows: [Row],
        runs: [Run],
        keptKeys: Set<String>,
        file: (String) -> File?
    ) -> (retired: [Int], late: Int) {
        let runs = runs.sorted { $0.startedAt < $1.startedAt }
        let starts = runs.map(\.startedAt)
        /// Where the ledger puts a row: under no turn (late), under a
        /// completed run, or under a run that has not finished.
        enum Timing { case late, during(Int), open }
        func timing(_ landed: Date) -> Timing {
            // The last run started at or before `landed`.
            var low = 0, high = starts.count
            while low < high {
                let mid = (low + high) / 2
                if starts[mid] <= landed { low = mid + 1 } else { high = mid }
            }
            guard low > 0 else { return .late }
            let index = low - 1
            guard let end = runs[index].completedAt else { return .open }
            return landed > end.addingTimeInterval(TaskArtifactRegistration.indexingGrace) ? .late : .during(index)
        }

        var groups: [String: [(index: Int, timing: Timing)]] = [:]
        for (index, row) in rows.enumerated() where !keptKeys.contains(row.key) {
            groups[row.key, default: []].append((index, timing(row.createdAt)))
        }
        // A file with a row the ledger shows under an unfinished run keeps it.
        groups = groups.filter { _, members in
            !members.contains { member in
                if case .open = member.timing { return true }
                return false
            }
        }

        // Upper bound of each run's sweep, before any file is read.
        var bound: [Int: Int] = [:]
        for members in groups.values {
            for case let (_, .during(run)) in members { bound[run, default: 0] += 1 }
        }
        let limit = TaskArtifactRegistration.perRunLimit
        var swept: [Int: Int] = [:]
        var candidates: [(key: String, modifiedAt: Date?)] = []
        for (key, members) in groups {
            let during = members.compactMap { if case let .during(run) = $0.timing { return run } else { return nil } }
            guard during.allSatisfy({ bound[$0, default: 0] > limit }), let facts = file(key) else { continue }
            // A swept row's file was neither created nor modified within the
            // window discovery gives the run. A date that does not read may
            // be in it.
            let written = during.contains { run in
                let lower = runs[run].startedAt.addingTimeInterval(-2)
                let upper = (runs[run].completedAt ?? .distantFuture).addingTimeInterval(2)
                return [facts.createdAt, facts.modifiedAt].contains { date in
                    date.map { $0 >= lower && $0 <= upper } ?? true
                }
            }
            guard !written else { continue }
            // Counted whether or not the file has changed since: the sweep
            // is the run's, the change the file's.
            for run in during { swept[run, default: 0] += 1 }
            candidates.append((key, facts.modifiedAt))
        }
        let sweptRuns = Set(swept.filter { $0.value > limit }.keys)
        var retired: [Int] = []
        var late = 0
        for candidate in candidates {
            let members = groups[candidate.key] ?? []
            let firstRow = members.map { rows[$0.index].createdAt }.min()
            guard let modifiedAt = candidate.modifiedAt, let firstRow, modifiedAt <= firstRow else { continue }
            let allRetirable = members.allSatisfy {
                switch $0.timing {
                case .late: return true
                case let .during(run): return sweptRuns.contains(run)
                case .open: return false
                }
            }
            guard allRetirable else { continue }
            for member in members {
                retired.append(member.index)
                if case .late = member.timing { late += 1 }
            }
        }
        return (retired.sorted(), late)
    }

    /// A relative path, standardized, without a leading `./`; nil for an
    /// absolute or empty one. String work only.
    static func relativeTail(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\\", with: "/")
        guard !trimmed.isEmpty, !trimmed.hasPrefix("/") else { return nil }
        let standardized = URL(fileURLWithPath: "/" + trimmed, isDirectory: false).standardizedFileURL.path
        let tail = String(standardized.dropFirst())
        // `./` alone comes out as `/.` before macOS 26, and as `/` since.
        return tail.isEmpty || tail == "." ? nil : tail
    }

    /// Every relative path that names `key` from a folder above it:
    /// `c.md`, `b/c.md` and `a/b/c.md` for `/a/b/c.md`.
    static func tails(of key: String) -> [String] {
        var tails: [String] = []
        var end = key.endIndex
        while let slash = key[..<end].lastIndex(of: "/") {
            let tail = key[key.index(after: slash)...]
            if !tail.isEmpty { tails.append(String(tail)) }
            end = slash
        }
        return tails
    }

    /// The task folder in the walk's two spellings, and the key a row's path
    /// is grouped by: the path standardized, its folder prefix written the
    /// standardized way. Nil for a path outside the folder. Text only; the
    /// walk check settles links below the folder.
    struct Folder {
        let path: String
        let resolvedPath: String

        init(taskFolder: String) {
            guard !taskFolder.isEmpty else {
                path = ""
                resolvedPath = ""
                return
            }
            let url = URL(fileURLWithPath: taskFolder)
            path = url.standardizedFileURL.path
            resolvedPath = url.resolvingSymlinksInPath().standardizedFileURL.path
        }

        func key(_ raw: String) -> String? {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.hasPrefix("/"), !path.isEmpty else { return nil }
            let standardized = FilePathForm.isStandardizedAbsolute(trimmed)
                ? trimmed
                : URL(fileURLWithPath: trimmed).standardizedFileURL.path
            if standardized.hasPrefix(path + "/") { return standardized }
            if resolvedPath != path, standardized.hasPrefix(resolvedPath + "/") {
                return path + standardized.dropFirst(resolvedPath.count)
            }
            return nil
        }
    }

    /// Detaches the rows from their task in one assignment, then deletes
    /// them; see `GeneratedDependencyArtifactRetirement` for why.
    private static func retire(
        _ rows: [Artifact],
        of task: AgentTask,
        owner: PersistentIdentifier,
        modelContext: ModelContext
    ) throws {
        let retired = Set(rows.map(\.persistentModelID))
        let owned = try modelContext.fetch(FetchDescriptor<Artifact>(predicate: TaskOwnerPredicate.pick(
            for: owner, in: modelContext,
            indexed: TaskOwnerPredicate.artifacts(ownedBy: owner),
            portable: #Predicate<Artifact> { $0.task?.persistentModelID == owner })))
        task.artifacts = owned.filter { !retired.contains($0.persistentModelID) }
        for row in rows {
            modelContext.delete(row)
        }
        modelContext.insert(TaskEvent(
            task: task,
            eventType: TaskEventTypes.System.info,
            payload: "ASTRA removed \(rows.count == 1 ? "a file record" : "\(rows.count) file records") that a folder scan added late or in bulk. The task folder still lists those files, and the files themselves were not touched."
        ))
        try modelContext.save()
    }
}
