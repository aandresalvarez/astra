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

    /// The task's rows its context holds unsaved, as they are now.
    let unsaved: [Row]
    /// Saved rows fetched so far, over every read.
    private(set) var savedRowsRead = 0
    private let owner: PersistentIdentifier
    private let container: ModelContainer?
    private let superseded: Set<PersistentIdentifier>
    private lazy var store: ModelContext? = container.map { container in
        let store = ModelContext(container)
        store.autosaveEnabled = false
        return store
    }

    init(task: AgentTask) {
        let owner = task.persistentModelID
        self.owner = owner
        guard let context = task.modelContext else {
            // Nothing to read: a task outside any context has no saved rows,
            // and none of its own that a context tracks.
            unsaved = []
            superseded = []
            container = nil
            return
        }
        var unsaved: [Row] = []
        var superseded = Set<PersistentIdentifier>()
        let inserted = context.insertedModelsArray
        for model in inserted + context.changedModelsArray {
            guard let artifact = model as? Artifact else { continue }
            superseded.insert(artifact.persistentModelID)
            if artifact.task?.persistentModelID == owner {
                unsaved.append(Row(
                    id: artifact.id, path: artifact.path, type: artifact.type,
                    version: artifact.version, createdAt: artifact.createdAt
                ))
            }
        }
        for model in context.deletedModelsArray {
            if let artifact = model as? Artifact { superseded.insert(artifact.persistentModelID) }
        }
        self.unsaved = unsaved
        self.superseded = superseded
        // A task the store has not seen has no saved rows.
        container = inserted.contains { $0.persistentModelID == owner } ? nil : context.container
    }

    /// The saved rows whose stored path is one of `paths`, in no particular
    /// order. Unsaved rows are not among them. Asked in batches: a long task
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
            for artifact in fetched where !superseded.contains(artifact.persistentModelID) {
                rows.append(Row(
                    id: artifact.id, path: artifact.path, type: artifact.type,
                    version: artifact.version, createdAt: artifact.createdAt
                ))
            }
        }
        return rows
    }

    static let pathsPerQuery = 500

    /// The newest `count` saved rows, newest first, and the date of the last
    /// one when there may be more: every saved row newer than it is among
    /// them, and some rows of its own date may not be. Nil once every saved
    /// row has been read. Unsaved rows are not among them.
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
            .filter { !superseded.contains($0.persistentModelID) }
            .map { DatedPath(path: $0.path, createdAt: $0.createdAt) }
        return (rows, page.count < count ? nil : page.last?.createdAt)
    }
}
