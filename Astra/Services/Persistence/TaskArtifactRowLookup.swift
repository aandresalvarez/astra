import Foundation
import SwiftData
import ASTRAModels

/// One task's artifact rows for a few paths or one stretch of time, read
/// without loading the task's artifact list.
///
/// Recording a file used to read every row the task had: the next version of
/// a path came from filtering the whole list, and every run close resolved
/// and stat'd each row, twice per settlement. On a task with 30,323 rows one
/// close pass held the main actor for about 9 s. These reads ask the store
/// only for the rows that answer the question, and SQLite finds them through
/// indexes of their own (`PersistentStoreSearchIndexes`) under either
/// spelling of the owner predicate.
///
/// Rows are matched by the path they store. Both writers store the
/// normalized path (`TaskArtifactPathNormalizer`); older and imported rows
/// may carry another spelling of it, which `StoredSpellings` lists.
///
/// Every read of rows by owner goes through a `RowSource`, the context
/// capsule's (`TaskContextArtifactRows`) included: saved rows from a context
/// of their own, unsaved ones from the task's context, and a task without a
/// context from its list. The reads here also fall back to the list when the
/// store cannot answer, and return models of the task's own context.
@MainActor
enum TaskArtifactRowLookup {
    /// Rows a read went through, for tests that pin what a read costs. Bound
    /// with `$readCount.withValue`, so concurrent tests do not share it.
    final class ReadCount: @unchecked Sendable {
        var rows = 0
    }

    @TaskLocal static var readCount: ReadCount?

    /// Paths per store query: one bound value each, well under SQLite's
    /// limit on bound values.
    static let pathBatchSize = 500

    /// The task's rows stored at any of `paths`, as models of the task's
    /// own context.
    static func rows(of task: AgentTask, storedAt paths: Set<String>) -> [Artifact] {
        guard !paths.isEmpty else { return [] }
        let matches: (Artifact) -> Bool = { paths.contains($0.path) }
        guard let source = RowSource(task: task) else { return listedRows(of: task, matching: matches) }
        defer { readCount?.rows += source.savedRowsRead }
        let pending = unsavedRows(of: source, matching: matches)
        guard source.store != nil else { return pending }
        guard let saved = try? source.savedRows(storedAt: paths) else { return listedRows(of: task, matching: matches) }
        let models = saved.compactMap { source.context.model(for: $0.persistentModelID) as? Artifact }
        return withExtendedLifetime(source) { models + pending }
    }

    /// The highest version among the task's rows stored at any of `paths`,
    /// 0 when it has none: per path, one saved row, the highest, and the
    /// unsaved ones. A query names one path: SQLite then reads the highest row
    /// straight from an index ordered by version, where for several paths at
    /// once it reads and sorts every version of the file. When the context
    /// changed or deleted the highest saved rows, it reads a few more, never
    /// the file's history.
    static func highestVersion(storedAt paths: Set<String>, in task: AgentTask) -> Int {
        guard !paths.isEmpty else { return 0 }
        let matches: (Artifact) -> Bool = { paths.contains($0.path) }
        guard let source = RowSource(task: task) else {
            return listedRows(of: task, matching: matches).map(\.version).max() ?? 0
        }
        defer { readCount?.rows += source.savedRowsRead }
        var highest = unsavedRows(of: source, matching: matches).map(\.version).max() ?? 0
        guard source.store != nil else { return highest }
        for path in paths.sorted() {
            guard let saved = highestSavedVersion(storedAt: path, in: source) else {
                return listedRows(of: task, matching: matches).map(\.version).max() ?? 0
            }
            highest = max(highest, saved)
        }
        return withExtendedLifetime(source) { highest }
    }

    /// The highest version among the saved rows stored at `path` that the
    /// task's context has not changed or deleted; nil when the store cannot
    /// answer.
    ///
    /// It reads the highest row first. A row the context changed or deleted
    /// no longer speaks for itself, so it reads again from the top, twice as
    /// many rows each time, until a row the context left alone turns up. Every
    /// row above that one sorts first, so it is the highest even where versions
    /// tie, and the rows read stay within four times the changed ones on top.
    private static func highestSavedVersion(storedAt path: String, in source: RowSource) -> Int? {
        var descriptor = FetchDescriptor<Artifact>(
            predicate: source.pathPredicate([path]),
            sortBy: [SortDescriptor(\Artifact.version, order: .reverse)]
        )
        var limit = 1
        while true {
            descriptor.fetchLimit = limit
            guard let saved = try? source.fetch(descriptor) else { return nil }
            if let row = saved.first(where: { !source.supersedes($0.persistentModelID) }) {
                return row.version
            }
            guard saved.count == limit else { return 0 }
            limit *= 2
        }
    }

    /// How many of the task's rows were created inside `window`.
    static func rowCount(of task: AgentTask, createdIn window: Range<Date>) -> Int {
        let matches: (Artifact) -> Bool = { window.contains($0.createdAt) }
        guard let source = RowSource(task: task) else { return listedRows(of: task, matching: matches).count }
        defer { readCount?.rows += source.savedRowsRead }
        let pending = unsavedRows(of: source, matching: matches)
        guard source.store != nil else { return pending.count }
        let owner = source.owner
        let start = window.lowerBound
        let end = window.upperBound
        var descriptor = FetchDescriptor<Artifact>(predicate: source.ownerPredicate(
            indexed: TaskOwnerPredicate.artifacts(ownedBy: owner, createdFrom: start, before: end),
            portable: #Predicate<Artifact> {
                $0.task?.persistentModelID == owner && $0.createdAt >= start && $0.createdAt < end
            }
        ))
        descriptor.propertiesToFetch = [\Artifact.createdAt]
        guard let saved = try? source.fetch(descriptor) else { return listedRows(of: task, matching: matches).count }
        let savedCount = saved.filter { !source.supersedes($0.persistentModelID) }.count
        return withExtendedLifetime(source) { savedCount + pending.count }
    }

    /// Which of `paths` some row of the task is stored at. Reads each such
    /// row's path and nothing else.
    static func storedPaths(of task: AgentTask, among paths: Set<String>) -> Set<String> {
        guard !paths.isEmpty else { return [] }
        let matches: (Artifact) -> Bool = { paths.contains($0.path) }
        guard let source = RowSource(task: task) else { return Set(listedRows(of: task, matching: matches).map(\.path)) }
        defer { readCount?.rows += source.savedRowsRead }
        var found = Set(unsavedRows(of: source, matching: matches).map(\.path))
        guard source.store != nil else { return found }
        guard let saved = try? source.savedRows(storedAt: paths, fetching: [\Artifact.path]) else {
            return Set(listedRows(of: task, matching: matches).map(\.path))
        }
        found.formUnion(saved.map(\.path))
        return withExtendedLifetime(source) { found }
    }

    /// The task's list, for a task outside any context: a launch's copy,
    /// whose rows were copied into it and are in no store. Reads every row.
    static func listedRows(of task: AgentTask) -> [Artifact] {
        let rows = task.artifacts
        readCount?.rows += rows.count
        return rows.filter { !$0.isDeleted }
    }

    private static func listedRows(of task: AgentTask, matching matches: (Artifact) -> Bool) -> [Artifact] {
        listedRows(of: task).filter(matches)
    }

    private static func unsavedRows(of source: RowSource, matching matches: (Artifact) -> Bool) -> [Artifact] {
        let rows = source.unsaved.filter(matches)
        readCount?.rows += rows.count
        return rows
    }
}

// MARK: - Reading

extension TaskArtifactRowLookup {
    /// Where a read finds a task's rows, for a task its context holds.
    ///
    /// Saved rows are read through a context of their own, so they are judged
    /// by their saved values and a read never touches the task's context.
    /// (Asking the task's context for saved rows only, `includePendingChanges
    /// = false`, writes the stored values over the unsaved ones of every
    /// changed row it returns, and the next save keeps them.) Rows the task's
    /// context holds inserted or changed and not saved count by their current
    /// values instead; the saved values of a row it changed or deleted no
    /// longer count, and a deleted row never counts. Together they give what
    /// the task's list would have given. A task the store has not seen has
    /// only unsaved rows, so the store is not asked. Costs as many rows as the
    /// context holds unsaved, not the task's history.
    @MainActor
    final class RowSource {
        let owner: PersistentIdentifier
        /// The task's context.
        let context: ModelContext
        /// The rows of the task its context holds inserted or changed and not
        /// saved, as they are now.
        let unsaved: [Artifact]
        /// The store's rows by their saved values; nil for a task the store has
        /// not seen.
        let store: ModelContext?
        /// Saved rows fetched so far, over every read through this source.
        private(set) var savedRowsRead = 0
        /// Saved rows whose saved values no longer count: changed or deleted.
        private let superseded: Set<PersistentIdentifier>

        /// Nil for a task outside any context: its rows are its list
        /// (`listedRows(of:)`).
        init?(task: AgentTask) {
            guard let context = task.modelContext else { return nil }
            let owner = task.persistentModelID
            var unsaved: [Artifact] = []
            var superseded = Set<PersistentIdentifier>()
            let inserted = context.insertedModelsArray
            for model in inserted + context.changedModelsArray {
                guard let artifact = model as? Artifact else { continue }
                superseded.insert(artifact.persistentModelID)
                if !artifact.isDeleted, artifact.task?.persistentModelID == owner { unsaved.append(artifact) }
            }
            for model in context.deletedModelsArray where model is Artifact {
                superseded.insert(model.persistentModelID)
            }
            self.owner = owner
            self.context = context
            self.unsaved = unsaved
            self.superseded = superseded
            // A task the store has not seen: its identifier is temporary
            // until the first save, and its context holds it inserted.
            if owner.storeIdentifier == nil || inserted.contains(where: { $0.persistentModelID == owner }) {
                store = nil
            } else {
                let store = ModelContext(context.container)
                store.autosaveEnabled = false
                self.store = store
            }
        }

        func supersedes(_ id: PersistentIdentifier) -> Bool {
            superseded.contains(id)
        }

        /// `indexed` or `portable`, whichever this store runs (`TaskOwnerPredicate`).
        func ownerPredicate(indexed: Predicate<Artifact>, portable: Predicate<Artifact>) -> Predicate<Artifact> {
            guard let store else { return portable }
            return TaskOwnerPredicate.pick(for: owner, in: store, indexed: indexed, portable: portable)
        }

        /// The task's rows stored at any of `paths`.
        func pathPredicate(_ paths: [String]) -> Predicate<Artifact> {
            let owner = owner
            return ownerPredicate(
                indexed: TaskOwnerPredicate.artifacts(ownedBy: owner, paths: paths),
                portable: #Predicate<Artifact> { $0.task?.persistentModelID == owner && paths.contains($0.path) }
            )
        }

        /// Saved rows by their saved values, superseded ones included; none for
        /// a task the store has not seen.
        func fetch(_ descriptor: FetchDescriptor<Artifact>) throws -> [Artifact] {
            guard let store else { return [] }
            let rows = try store.fetch(descriptor)
            savedRowsRead += rows.count
            return rows
        }

        /// The saved rows stored at any of `paths` whose saved values still
        /// count, fetching `properties` only when given. Asked in batches of
        /// `pathBatchSize` paths, sorted: a long task has runs that reported
        /// thousands of files, and one query binds each path it names.
        func savedRows(
            storedAt paths: Set<String>,
            fetching properties: [PartialKeyPath<Artifact>] = []
        ) throws -> [Artifact] {
            let sorted = paths.sorted()
            var rows: [Artifact] = []
            for start in stride(from: 0, to: sorted.count, by: TaskArtifactRowLookup.pathBatchSize) {
                let batch = Array(sorted[start..<min(start + TaskArtifactRowLookup.pathBatchSize, sorted.count)])
                var descriptor = FetchDescriptor<Artifact>(predicate: pathPredicate(batch))
                if !properties.isEmpty { descriptor.propertiesToFetch = properties }
                rows += try fetch(descriptor).filter { !supersedes($0.persistentModelID) }
            }
            return rows
        }
    }
}

// MARK: - Spellings

extension TaskArtifactRowLookup {
    /// The paths a task's rows may store for one file, given the path it
    /// normalizes to (`TaskArtifactPathNormalizer`). Rows the app writes store
    /// that path; older and imported rows may store another spelling that
    /// normalizes to it:
    /// - the task folder or workspace spelled as the task names it, or
    ///   standardized, where the path has them resolved;
    /// - macOS's `/private` prefix added or dropped, which resolving drops or
    ///   keeps depending on whether the file exists at that moment;
    /// - any of these relative to the root a relative path is resolved
    ///   against (the workspace, else the task folder's parent), as rows
    ///   written before paths were normalized and rows imported from such a
    ///   task store them.
    ///
    /// A listing's own spelling of the file is added when given. Lexical only:
    /// a path below or outside the roots that a symlink of its own leads to is
    /// not here.
    struct StoredSpellings: Sendable {
        /// Each root as the task names it and standardized, by its resolved
        /// spelling: the task folder and the workspace.
        private let renamedRoots: [(resolved: String, spellings: [String])]
        /// The roots a relative row path is resolved against, in the spellings
        /// a path can start with.
        private let relativeRoots: [String]

        @MainActor
        init(task: AgentTask) {
            let access = TaskWorkspaceAccess(task: task)
            let taskFolder = access.taskFolder
            let workspacePath = access.effectiveWorkspacePath
            self.init(
                taskFolder: taskFolder,
                workspacePath: workspacePath,
                scope: TaskOutputVisibilityScope(taskFolder: taskFolder, workspacePath: workspacePath)
            )
        }

        /// `scope` is the two roots resolved, as `TaskOutputVisibilityScope`
        /// resolves `taskFolder` and `workspacePath`.
        init(taskFolder: String, workspacePath: String, scope: TaskOutputVisibilityScope) {
            var renamedRoots: [(resolved: String, spellings: [String])] = []
            for (named, root) in [(taskFolder, scope.taskFolder), (workspacePath, scope.workspace)]
            where !root.resolved.isEmpty {
                renamedRoots.append((root.resolved, [named, root.standardized]))
            }
            self.renamedRoots = renamedRoots
            let base = workspacePath.isEmpty
                ? URL(fileURLWithPath: taskFolder).deletingLastPathComponent().path
                : workspacePath
            guard !base.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                relativeRoots = []
                return
            }
            let resolvedBase = workspacePath.isEmpty ? TaskOutputArtifactPathPolicy.ResolvedRoot(base) : scope.workspace
            var roots: Set<String> = [base, resolvedBase.resolved]
            for root in roots {
                if let other = Self.privatePrefixToggled(root) { roots.insert(other) }
            }
            relativeRoots = roots.sorted()
        }

        /// The paths a row of the file at `path`, normalized, may store, and
        /// those of `listed`, the spelling a listing gave it.
        func of(_ path: String, listedAs listed: String? = nil) -> Set<String> {
            var absolute: Set<String> = [path]
            if let listed { absolute.insert(listed) }
            for (resolved, spellings) in renamedRoots {
                let rest: String
                if path == resolved {
                    rest = ""
                } else if path.hasPrefix(resolved + "/") {
                    rest = String(path.dropFirst(resolved.count))
                } else {
                    continue
                }
                for spelling in spellings { absolute.insert(spelling + rest) }
            }
            for spelling in absolute {
                if let other = Self.privatePrefixToggled(spelling) { absolute.insert(other) }
            }
            var spellings = absolute
            for spelling in absolute {
                for root in relativeRoots {
                    let prefix = root.hasSuffix("/") ? root : root + "/"
                    if prefix.count > 1, spelling.hasPrefix(prefix) {
                        spellings.insert(String(spelling.dropFirst(prefix.count)))
                    }
                }
            }
            return spellings
        }

        private static func privatePrefixToggled(_ path: String) -> String? {
            if path.hasPrefix("/private/") { return String(path.dropFirst("/private".count)) }
            for top in ["/var/", "/tmp/", "/etc/"] where path.hasPrefix(top) { return "/private" + path }
            return nil
        }
    }
}
