import Foundation
import SwiftData
import ASTRAModels

/// A task's artifact rows as the context capsule reads them: without its
/// whole list.
///
/// `task.artifacts` loads every row whole, the file a tool wrote included, and
/// the capsule read it on every refresh to keep 30 references: 30,338 rows
/// mapped and sorted on the main actor on the longest task, each time a run
/// closed. The capsule needs much less (see `artifactReferences`): every row
/// of the files it keeps, whether a few files have a row at all, and the
/// newest rows only when runs reported fewer files than it keeps.
///
/// Saved rows are read in a context of their own. Asked of the task's context
/// with its unsaved changes left out, a fetch writes the stored values over
/// the unsaved ones of every changed row it returns, and the next save keeps
/// them. The task's context supplies what it holds unsaved instead: its
/// inserted and changed rows of the task count as they are now, and the
/// stored values of every row it changed or deleted no longer count. A task
/// the store has not seen has only unsaved rows.
///
/// The capsule finds a file's saved rows by the paths they may store, and a
/// few rows store a path no file's spellings include. Those are read whole
/// once, with the unsaved ones (`held`):
/// - saved rows whose path is relative, as an imported task may store it
///   (`./tasks/…`): one query, 9 ms over 30,000 rows. Rows the app writes
///   store their path absolute and normalized; matching an absolute path
///   with a `.`, `..` or empty part too cost eight times that, and no row
///   in use has one;
/// - every row of a task outside any context, a launch's copy of a task,
///   whose rows were copied into it and are in no store.
@MainActor
final class TaskContextArtifactRows {
    struct Row {
        let id: UUID
        /// As stored: the capsule normalizes it.
        let path: String
        let type: String
        let version: Int
        let createdAt: Date
    }

    struct DatedPath {
        let path: String
        let createdAt: Date
    }

    /// Rows read whole, as they are now: the task's context's unsaved ones,
    /// and those a read by path may miss. The reads below never return them.
    let held: [Row]
    /// Saved rows fetched so far, over every read.
    private(set) var savedRowsRead: Int
    private let owner: PersistentIdentifier
    private let store: ModelContext?
    /// Saved rows the reads skip: `held` has them, or the task's context
    /// changed or deleted them.
    private let skipped: Set<PersistentIdentifier>

    init(task: AgentTask) throws {
        let owner = task.persistentModelID
        self.owner = owner
        guard let context = task.modelContext else {
            // A launch's copy of the task: its rows are in memory, and no
            // store has them.
            held = task.artifacts.map(Row.init)
            savedRowsRead = 0
            skipped = []
            store = nil
            return
        }
        var held: [Row] = []
        var skipped = Set<PersistentIdentifier>()
        let inserted = context.insertedModelsArray
        for model in inserted + context.changedModelsArray {
            guard let artifact = model as? Artifact else { continue }
            skipped.insert(artifact.persistentModelID)
            if artifact.task?.persistentModelID == owner { held.append(Row(artifact)) }
        }
        for model in context.deletedModelsArray {
            if let artifact = model as? Artifact { skipped.insert(artifact.persistentModelID) }
        }
        var savedRowsRead = 0
        if inserted.contains(where: { $0.persistentModelID == owner }) {
            // A task the store has not seen has no saved rows.
            store = nil
        } else {
            let store = ModelContext(context.container)
            store.autosaveEnabled = false
            let relative = try store.fetch(FetchDescriptor<Artifact>(predicate: TaskOwnerPredicate.pick(
                for: owner,
                in: store,
                indexed: TaskOwnerPredicate.artifactsStoredRelative(ownedBy: owner),
                portable: #Predicate<Artifact> { $0.task?.persistentModelID == owner && !$0.path.starts(with: "/") }
            )))
            savedRowsRead = relative.count
            for artifact in relative where !skipped.contains(artifact.persistentModelID) {
                skipped.insert(artifact.persistentModelID)
                held.append(Row(artifact))
            }
            self.store = store
        }
        self.held = held
        self.skipped = skipped
        self.savedRowsRead = savedRowsRead
    }

    /// The saved rows whose stored path is one of `paths`, in no particular
    /// order. Held rows are not among them. Asked in batches: a long task
    /// has runs that reported thousands of files, and one query binds each
    /// path it names.
    func savedRows(storedAt paths: Set<String>) throws -> [Row] {
        guard !paths.isEmpty, let store else { return [] }
        let owner = owner
        let all = Array(paths)
        var rows: [Row] = []
        for start in stride(from: 0, to: all.count, by: Self.pathsPerQuery) {
            let paths = Array(all[start..<min(start + Self.pathsPerQuery, all.count)])
            let descriptor = FetchDescriptor<Artifact>(predicate: TaskOwnerPredicate.pick(
                for: owner,
                in: store,
                indexed: TaskOwnerPredicate.artifacts(ownedBy: owner, storedAt: paths),
                portable: #Predicate<Artifact> { $0.task?.persistentModelID == owner && paths.contains($0.path) }
            ))
            let fetched = try store.fetch(descriptor)
            savedRowsRead += fetched.count
            rows += fetched.filter { !skipped.contains($0.persistentModelID) }.map(Row.init)
        }
        return rows
    }

    static let pathsPerQuery = 500

    /// The newest `count` saved rows, newest first, and the date of the last
    /// one when there may be more: every saved row newer than it is among
    /// them, and some rows of its own date may not be. Nil once every saved
    /// row has been read. Held rows are not among them.
    func newestSavedRows(count: Int) throws -> (rows: [DatedPath], horizon: Date?) {
        guard count > 0, let store else { return ([], nil) }
        let owner = owner
        var descriptor = FetchDescriptor<Artifact>(
            predicate: TaskOwnerPredicate.pick(
                for: owner,
                in: store,
                indexed: TaskOwnerPredicate.artifacts(ownedBy: owner),
                portable: #Predicate<Artifact> { $0.task?.persistentModelID == owner }
            ),
            sortBy: [SortDescriptor(\.createdAt, order: .reverse), SortDescriptor(\.version, order: .reverse)]
        )
        descriptor.propertiesToFetch = [\.path, \.createdAt]
        descriptor.fetchLimit = count
        let page = try store.fetch(descriptor)
        savedRowsRead += page.count
        let rows = page
            .filter { !skipped.contains($0.persistentModelID) }
            .map { DatedPath(path: $0.path, createdAt: $0.createdAt) }
        return (rows, page.count < count ? nil : page.last?.createdAt)
    }
}

private extension TaskContextArtifactRows.Row {
    init(_ artifact: Artifact) {
        self.init(
            id: artifact.id, path: artifact.path, type: artifact.type,
            version: artifact.version, createdAt: artifact.createdAt
        )
    }
}
