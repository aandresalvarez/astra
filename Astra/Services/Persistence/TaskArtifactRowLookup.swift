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
/// may carry another spelling of it, which `storedSpellings` lists.
///
/// Saved rows are read through a context of their own, so they are judged by
/// their saved values and a read never touches the caller's context. (Asking
/// the caller's context for saved rows only, `includePendingChanges = false`,
/// discarded the unsaved changes of the rows it returned.) Rows the caller's
/// context holds inserted or changed and not saved are judged by their current
/// values; a deleted row never counts. Together they give what the task's list
/// would have given. A task never saved has only unsaved rows, so the store is
/// not asked. A task without a context, or a store that cannot answer, is read
/// from its list instead.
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
        guard let context = task.modelContext else { return listedRows(of: task, matching: matches) }
        let owner = task.persistentModelID
        let pending = PendingRows(ownedBy: owner, in: context, matching: matches)
        guard owner.storeIdentifier != nil else { return pending.rows }
        let store = ModelContext(context.container)
        var savedIDs: [PersistentIdentifier] = []
        for batch in batches(of: paths) {
            let descriptor = FetchDescriptor<Artifact>(predicate: pathPredicate(owner: owner, paths: batch, in: store))
            guard let rows = fetch(descriptor, in: store) else { return listedRows(of: task, matching: matches) }
            savedIDs += rows.map(\.persistentModelID).filter { !pending.supersedes($0) }
        }
        let saved = savedIDs.compactMap { context.model(for: $0) as? Artifact }
        return withExtendedLifetime(store) { saved + pending.rows }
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
        guard let context = task.modelContext else {
            return listedRows(of: task, matching: matches).map(\.version).max() ?? 0
        }
        let owner = task.persistentModelID
        let pending = PendingRows(ownedBy: owner, in: context, matching: matches)
        var highest = pending.rows.map(\.version).max() ?? 0
        guard owner.storeIdentifier != nil else { return highest }
        let store = ModelContext(context.container)
        for path in paths.sorted() {
            guard let saved = highestSavedVersion(storedAt: path, owner: owner, pending: pending, in: store) else {
                return listedRows(of: task, matching: matches).map(\.version).max() ?? 0
            }
            highest = max(highest, saved)
        }
        return withExtendedLifetime(store) { highest }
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
    private static func highestSavedVersion(
        storedAt path: String,
        owner: PersistentIdentifier,
        pending: PendingRows,
        in store: ModelContext
    ) -> Int? {
        var descriptor = FetchDescriptor<Artifact>(
            predicate: pathPredicate(owner: owner, paths: [path], in: store),
            sortBy: [SortDescriptor(\Artifact.version, order: .reverse)]
        )
        var limit = 1
        while true {
            descriptor.fetchLimit = limit
            guard let saved = fetch(descriptor, in: store) else { return nil }
            if let row = saved.first(where: { !pending.supersedes($0.persistentModelID) }) {
                return row.version
            }
            guard saved.count == limit else { return 0 }
            limit *= 2
        }
    }

    /// How many of the task's rows were created inside `window`.
    static func rowCount(of task: AgentTask, createdIn window: Range<Date>) -> Int {
        let matches: (Artifact) -> Bool = { window.contains($0.createdAt) }
        guard let context = task.modelContext else { return listedRows(of: task, matching: matches).count }
        let owner = task.persistentModelID
        let pending = PendingRows(ownedBy: owner, in: context, matching: matches)
        guard owner.storeIdentifier != nil else { return pending.rows.count }
        let store = ModelContext(context.container)
        let start = window.lowerBound
        let end = window.upperBound
        var descriptor = FetchDescriptor<Artifact>(predicate: TaskOwnerPredicate.pick(
            for: owner,
            in: store,
            indexed: TaskOwnerPredicate.artifacts(ownedBy: owner, createdFrom: start, before: end),
            portable: #Predicate<Artifact> {
                $0.task?.persistentModelID == owner && $0.createdAt >= start && $0.createdAt < end
            }
        ))
        descriptor.propertiesToFetch = [\Artifact.createdAt]
        guard let saved = fetch(descriptor, in: store) else { return listedRows(of: task, matching: matches).count }
        let savedCount = saved.filter { !pending.supersedes($0.persistentModelID) }.count
        return withExtendedLifetime(store) { savedCount + pending.rows.count }
    }

    /// Which of `paths` some row of the task is stored at. Reads each such
    /// row's path and nothing else.
    static func storedPaths(of task: AgentTask, among paths: Set<String>) -> Set<String> {
        guard !paths.isEmpty else { return [] }
        let matches: (Artifact) -> Bool = { paths.contains($0.path) }
        guard let context = task.modelContext else { return Set(listedRows(of: task, matching: matches).map(\.path)) }
        let owner = task.persistentModelID
        let pending = PendingRows(ownedBy: owner, in: context, matching: matches)
        var found = Set(pending.rows.map(\.path))
        guard owner.storeIdentifier != nil else { return found }
        let store = ModelContext(context.container)
        for batch in batches(of: paths) {
            var descriptor = FetchDescriptor<Artifact>(predicate: pathPredicate(owner: owner, paths: batch, in: store))
            descriptor.propertiesToFetch = [\Artifact.path]
            guard let rows = fetch(descriptor, in: store) else {
                return Set(listedRows(of: task, matching: matches).map(\.path))
            }
            for row in rows where !pending.supersedes(row.persistentModelID) {
                found.insert(row.path)
            }
        }
        return withExtendedLifetime(store) { found }
    }

    // MARK: - Spellings

    /// The paths a row for the file at `path`, normalized, may store: that
    /// path; the listing's spelling of it; either with macOS's `/private`
    /// prefix added or dropped, which normalizing adds or drops depending on
    /// whether the file exists at that moment; and any of those relative to
    /// one of `roots`, as rows written before paths were normalized and rows
    /// imported from such a task store them. A relative path normalizes
    /// against the same root, so each of these normalizes to `path`.
    static func storedSpellings(of path: String, listedAs listed: String? = nil, relativeTo roots: [String]) -> Set<String> {
        var absolute: Set<String> = [path]
        if let listed { absolute.insert(listed) }
        for spelling in absolute {
            if let other = privatePrefixToggled(spelling) { absolute.insert(other) }
        }
        var spellings = absolute
        for spelling in absolute {
            for root in roots {
                let prefix = root.hasSuffix("/") ? root : root + "/"
                if prefix.count > 1, spelling.hasPrefix(prefix) {
                    spellings.insert(String(spelling.dropFirst(prefix.count)))
                }
            }
        }
        return spellings
    }

    /// The roots a relative row path is resolved against, as
    /// `TaskArtifactPathNormalizer` picks it, in the spellings a normalized
    /// path can start with.
    static func relativeRoots(of task: AgentTask) -> [String] {
        let access = TaskWorkspaceAccess(task: task)
        let workspacePath = access.effectiveWorkspacePath
        let base = workspacePath.isEmpty
            ? URL(fileURLWithPath: access.taskFolder).deletingLastPathComponent().path
            : workspacePath
        guard !base.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
        var roots: Set<String> = [base, URL(fileURLWithPath: base).resolvingSymlinksInPath().standardizedFileURL.path]
        for root in roots {
            if let other = privatePrefixToggled(root) { roots.insert(other) }
        }
        return roots.sorted()
    }

    private static func privatePrefixToggled(_ path: String) -> String? {
        if path.hasPrefix("/private/") { return String(path.dropFirst("/private".count)) }
        for top in ["/var/", "/tmp/", "/etc/"] where path.hasPrefix(top) { return "/private" + path }
        return nil
    }

    // MARK: - Reading

    private static func pathPredicate(
        owner: PersistentIdentifier,
        paths: [String],
        in store: ModelContext
    ) -> Predicate<Artifact> {
        TaskOwnerPredicate.pick(
            for: owner,
            in: store,
            indexed: TaskOwnerPredicate.artifacts(ownedBy: owner, paths: paths),
            portable: #Predicate<Artifact> { $0.task?.persistentModelID == owner && paths.contains($0.path) }
        )
    }

    private static func fetch(_ descriptor: FetchDescriptor<Artifact>, in store: ModelContext) -> [Artifact]? {
        guard let rows = try? store.fetch(descriptor) else { return nil }
        readCount?.rows += rows.count
        return rows
    }

    /// The task's list, for a task the store does not hold. Reads every row.
    private static func listedRows(of task: AgentTask, matching matches: (Artifact) -> Bool) -> [Artifact] {
        let rows = task.artifacts
        readCount?.rows += rows.count
        return rows.filter { !$0.isDeleted && matches($0) }
    }

    private static func batches(of paths: Set<String>) -> [[String]] {
        let sorted = paths.sorted()
        return stride(from: 0, to: sorted.count, by: pathBatchSize).map {
            Array(sorted[$0..<min($0 + pathBatchSize, sorted.count)])
        }
    }

    /// What the task's context holds unsaved for one task. Costs as many rows
    /// as the context holds unsaved, not the task's history.
    private struct PendingRows {
        /// Inserted and changed rows of the task that match, by current values.
        private(set) var rows: [Artifact] = []
        /// Saved rows whose saved values no longer count: changed or deleted.
        private var superseded = Set<PersistentIdentifier>()

        @MainActor
        init(ownedBy owner: PersistentIdentifier, in context: ModelContext, matching matches: (Artifact) -> Bool) {
            for model in context.insertedModelsArray + context.changedModelsArray {
                guard let artifact = model as? Artifact else { continue }
                superseded.insert(artifact.persistentModelID)
                if !artifact.isDeleted, artifact.task?.persistentModelID == owner, matches(artifact) {
                    rows.append(artifact)
                }
            }
            for model in context.deletedModelsArray where model is Artifact {
                superseded.insert(model.persistentModelID)
            }
            TaskArtifactRowLookup.readCount?.rows += rows.count
        }

        func supersedes(_ id: PersistentIdentifier) -> Bool {
            superseded.contains(id)
        }
    }
}
