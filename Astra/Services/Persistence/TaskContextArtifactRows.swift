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
/// Rows are read through `TaskArtifactRowLookup.RowSource`, as the lookup's
/// own reads are: saved rows by their saved values, the task's context's
/// unsaved ones as they are now. Unlike the lookup, a store that cannot
/// answer throws rather than reading the list, and rows come back as values.
///
/// The capsule finds a file's saved rows by the paths they may store
/// (`TaskArtifactRowLookup.StoredSpellings`), and a few rows store a path no
/// file's spellings include. Those are read whole once, with the unsaved
/// ones (`held`):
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
    var savedRowsRead: Int { source?.savedRowsRead ?? 0 }
    /// Nil for a launch's copy of the task: `held` has its rows.
    private let source: TaskArtifactRowLookup.RowSource?
    /// Saved rows `held` has, which the reads skip.
    private let heldSaved: Set<PersistentIdentifier>

    init(task: AgentTask) throws {
        guard let source = TaskArtifactRowLookup.RowSource(task: task) else {
            // A launch's copy of the task: its rows are in memory, and no
            // store has them.
            held = TaskArtifactRowLookup.listedRows(of: task).map(Row.init)
            heldSaved = []
            source = nil
            return
        }
        var held = source.unsaved.map(Row.init)
        var heldSaved = Set<PersistentIdentifier>()
        let owner = source.owner
        let relative = try source.fetch(FetchDescriptor<Artifact>(predicate: source.ownerPredicate(
            indexed: TaskOwnerPredicate.artifactsStoredRelative(ownedBy: owner),
            portable: #Predicate<Artifact> { $0.task?.persistentModelID == owner && !$0.path.starts(with: "/") }
        )))
        for artifact in relative where !source.supersedes(artifact.persistentModelID) {
            heldSaved.insert(artifact.persistentModelID)
            held.append(Row(artifact))
        }
        self.held = held
        self.heldSaved = heldSaved
        self.source = source
    }

    /// The saved rows whose stored path is one of `paths`, in no particular
    /// order. Held rows are not among them.
    func savedRows(storedAt paths: Set<String>) throws -> [Row] {
        guard !paths.isEmpty, let source else { return [] }
        return try source.savedRows(storedAt: paths)
            .filter { !heldSaved.contains($0.persistentModelID) }
            .map(Row.init)
    }

    /// The newest `count` saved rows, newest first, and the date of the last
    /// one when there may be more: every saved row newer than it is among
    /// them, and some rows of its own date may not be. Nil once every saved
    /// row has been read. Held rows are not among them.
    func newestSavedRows(count: Int) throws -> (rows: [DatedPath], horizon: Date?) {
        guard count > 0, let source else { return ([], nil) }
        let owner = source.owner
        var descriptor = FetchDescriptor<Artifact>(
            predicate: source.ownerPredicate(
                indexed: TaskOwnerPredicate.artifacts(ownedBy: owner),
                portable: #Predicate<Artifact> { $0.task?.persistentModelID == owner }
            ),
            sortBy: [SortDescriptor(\.createdAt, order: .reverse), SortDescriptor(\.version, order: .reverse)]
        )
        descriptor.propertiesToFetch = [\.path, \.createdAt]
        descriptor.fetchLimit = count
        let page = try source.fetch(descriptor)
        let rows = page
            .filter { !source.supersedes($0.persistentModelID) && !heldSaved.contains($0.persistentModelID) }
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
