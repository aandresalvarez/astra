import Foundation
import SwiftData
import ASTRAModels
import ASTRACore

/// Retires `Artifact` rows whose file sits inside a generated dependency
/// folder (`TaskOutputArtifactPathPolicy.generatedDependencyDirectoryNames`:
/// `.venv`, `site-packages`, `node_modules`, ...). Only the row goes; the file
/// on disk is never touched.
///
/// No such row is created any more: the folder walk prunes those folders and
/// a streamed file change into one is refused. The rows that remain predate
/// that filter. No reader shows them (the files-by-turn ledger, the capsule
/// and the Files card hide them by the same policy), and none holds stored
/// text, yet every send copies them into the launch copy, every settlement
/// stats them, every workspace export writes them, and the fork sheet counts
/// them as files to copy. One production store held 23,362 of them in five
/// tasks, 13,272 in one.
///
/// A row is retired only when its path *below its task folder or its
/// workspace* names a dependency folder (the roots where the writer refuses
/// and the capsule hides such a path), so a workspace that itself lives under
/// a folder called `venv` keeps its rows, and a row of a task with no
/// workspace is left alone. A row that carries saved text is kept. Each task
/// that loses rows gets one `system.info` event saying so, in the same save.
///
/// Rule-based rather than a one-time mark: a workspace import or a recovery
/// from an older mirror can bring such rows back, and the next launch retires
/// them again.
public enum GeneratedDependencyArtifactRetirement {
    public struct Report: Equatable, Sendable {
        /// Rows whose path names a dependency folder anywhere.
        public var matchedRows = 0
        /// Of those, rows whose dependency folder is below one of their task's
        /// roots: the rows this pass retires.
        public var retirableRows = 0
        /// Tasks owning at least one retirable row.
        public var taskCount = 0
        /// Rows deleted and saved (0 in a dry run).
        public var retiredRows = 0
        /// Tasks whose rows were deleted and saved.
        public var retiredTaskCount = 0
        /// Why the pass stopped early, if it did.
        public var failure: String?

        public init() {}
    }

    /// Startup's entry point: the pass in a context of its own, off the main
    /// actor, followed by one audit line with counts only.
    ///
    /// On a copy of a production store the pass found its 23,362 rows in
    /// 1.8 s and retired them in 1.5 s; with nothing left to retire it costs
    /// about 0.8 s, which is why it does not run on the main actor.
    @discardableResult
    public static func retireInBackground(container: ModelContainer) -> Task<Report, Never> {
        Task.detached(priority: .utility) {
            let start = DispatchTime.now().uptimeNanoseconds
            let context = ModelContext(container)
            context.autosaveEnabled = false
            let report = retire(modelContext: context)
            let elapsed = (DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
            AuditLoggingSeam.required.audit(.taskStats, category: "App", fields: [
                "operation": "dependency_artifact_retirement",
                "matched_rows": String(report.matchedRows),
                "retirable_rows": String(report.retirableRows),
                "retired_rows": String(report.retiredRows),
                "task_count": String(report.taskCount),
                "retired_task_count": String(report.retiredTaskCount),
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
        let matched: [Artifact]
        do {
            matched = try matchingRows(modelContext: modelContext)
        } catch {
            report.failure = String(describing: type(of: error))
            return report
        }
        report.matchedRows = matched.count

        var rootsByTask: [PersistentIdentifier: [TaskOutputArtifactPathPolicy.ResolvedRoot]] = [:]
        var retirableByTask: [PersistentIdentifier: (task: AgentTask, rows: [Artifact])] = [:]
        for artifact in matched {
            guard let task = artifact.task else { continue }
            let owner = task.persistentModelID
            let roots: [TaskOutputArtifactPathPolicy.ResolvedRoot]
            if let known = rootsByTask[owner] {
                roots = known
            } else {
                roots = taskRoots(for: task)
                rootsByTask[owner] = roots
            }
            // Judge the path the writer and the capsule judge: symlinks
            // resolved. An imported row keeps its path verbatim, and a
            // `node_modules` that links out of the workspace is outside it.
            let normalized = TaskArtifactPathNormalizer.normalizedPath(
                artifact.path, workspacePath: "", taskFolder: ""
            )
            guard isGeneratedDependencyPath(normalized, roots: roots) else { continue }
            // A row that carries saved text (a workspace import keeps it) is
            // the only copy of that text: keep it.
            if let content = artifact.content, !content.isEmpty { continue }
            retirableByTask[owner, default: (task, [])].rows.append(artifact)
        }
        report.retirableRows = retirableByTask.values.reduce(0) { $0 + $1.rows.count }
        report.taskCount = retirableByTask.count
        guard !dryRun else { return report }

        for (owner, entry) in retirableByTask {
            do {
                try retire(entry.rows, of: entry.task, owner: owner, modelContext: modelContext)
            } catch {
                report.failure = String(describing: type(of: error))
                return report
            }
            report.retiredRows += entry.rows.count
            report.retiredTaskCount += 1
        }
        return report
    }

    /// Detaches the rows from their task in one assignment, then deletes them.
    ///
    /// Deleting rows that are still attached makes the save take each one out
    /// of the task's loaded list separately: about 11 ms a row in a task of
    /// 13,000 rows, 134 s for one production store's 23,362 rows. Assigning
    /// the list once took 0.2 s and the save 0.5 s for the largest task. A
    /// batch delete is refused outright (the row's task has an inverse).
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
            payload: "ASTRA removed \(rows.count == 1 ? "a file record" : "\(rows.count) file records") for files inside generated dependency folders (such as .venv or node_modules) that no view listed. The files themselves were not touched."
        ))
        try modelContext.save()
    }

    /// Whether `path` names a dependency folder below one of `roots`. Text
    /// only: the caller resolves symlinks first, and each root is offered in
    /// both spellings.
    public static func isGeneratedDependencyPath(
        _ path: String,
        roots: [TaskOutputArtifactPathPolicy.ResolvedRoot]
    ) -> Bool {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("/") else { return false }
        let standardized = URL(fileURLWithPath: trimmed).standardizedFileURL.path
        for root in roots where !root.isEmpty {
            for base in [root.resolved, root.standardized] where !base.isEmpty {
                guard standardized.hasPrefix(base + "/") else { continue }
                let relative = String(standardized.dropFirst(base.count + 1))
                return TaskOutputArtifactPathPolicy.hasGeneratedDependencyComponent(relative)
            }
        }
        return false
    }

    /// The task folder, then the workspace that holds it: the two roots under
    /// which the artifact writer refuses and the capsule hides a dependency
    /// path. A path elsewhere (a pinned repository outside the workspace) is
    /// still recorded and shown, so its rows are not retired.
    private static func taskRoots(for task: AgentTask) -> [TaskOutputArtifactPathPolicy.ResolvedRoot] {
        let access = TaskWorkspaceAccess(task: task)
        let workspace = access.effectiveWorkspacePath
        guard !workspace.isEmpty else { return [] }
        return [.init(access.taskFolder), .init(workspace)]
    }

    /// Rows whose path names a dependency folder anywhere, each once. One
    /// query per name, matched in the store and ignoring case like the policy
    /// (`DerivedData`, `Pods`): a row in a `site-packages` inside a `.venv`
    /// answers two of them.
    private static func matchingRows(modelContext: ModelContext) throws -> [Artifact] {
        var seen = Set<PersistentIdentifier>()
        var rows: [Artifact] = []
        for name in TaskOutputArtifactPathPolicy.generatedDependencyDirectoryNames.sorted() {
            let needle = "/" + name + "/"
            var descriptor = FetchDescriptor<Artifact>(
                predicate: #Predicate<Artifact> { $0.path.localizedStandardContains(needle) }
            )
            // `content` too: the pass keeps a row with saved text, and an
            // unfetched property would fault once per row.
            descriptor.propertiesToFetch = [\.path, \.content]
            descriptor.relationshipKeyPathsForPrefetching = [\.task]
            for artifact in try modelContext.fetch(descriptor)
            where seen.insert(artifact.persistentModelID).inserted {
                rows.append(artifact)
            }
        }
        return rows
    }
}
