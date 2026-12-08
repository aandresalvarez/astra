import Foundation
import SwiftData
import ASTRAModels
import ASTRAPersistence

/// The files a worker handoff names as the task's artifacts: its newest ones.
///
/// A handoff lists at most `handoffLimit` paths, newest first. The candidates
/// are the task's artifact rows, each dated when it was made, and the output
/// files found on disk, each dated when it was last modified. A path that
/// several rows name, or that a row and a file both name, appears once, at its
/// newest date. A file with no modification date comes after every dated
/// path. Equal dates go by path.
///
/// The rows are not read whole. A long task holds tens of thousands of them,
/// each with the file it wrote, and reading them all on the main actor took up
/// to half a second when a run closed. They are fetched newest first, a page
/// at a time, until they name `limit` different paths newer than the last row
/// read. A row older than those cannot be newer than any of them, so it cannot
/// make the list. Rows that share the last date read are all read first: the
/// store orders them by version, the list by path.
enum TaskRecentArtifactPaths {
    static let handoffLimit = 30

    struct DatedPath: Sendable, Equatable {
        var path: String
        var date: Date?
    }

    struct Rows: Sendable {
        /// Different paths, newest first, at most the limit asked for.
        var newest: [DatedPath] = []
        /// Saved rows fetched to find them, over every page.
        var fetchedCount = 0
    }

    /// The `limit` newest different paths of `owner`'s rows in `context`,
    /// unsaved rows included. Saved rows are fetched newest first in pages
    /// that grow from `firstPage`; unsaved ones cost as many rows as the
    /// context holds unsaved, not the task's history.
    @MainActor
    static func newestRows(
        ownedBy owner: PersistentIdentifier,
        in context: ModelContext,
        limit: Int = handoffLimit,
        firstPage: Int = 64
    ) throws -> Rows {
        guard limit > 0 else { return Rows() }
        // The context's current values stand for the rows it holds unsaved;
        // the stored values of the rows it changed or deleted no longer count.
        var unsaved: [DatedPath] = []
        var superseded = Set<PersistentIdentifier>()
        let inserted = context.insertedModelsArray
        for model in inserted + context.changedModelsArray {
            guard let artifact = model as? Artifact else { continue }
            superseded.insert(artifact.persistentModelID)
            if artifact.task?.persistentModelID == owner {
                unsaved.append(DatedPath(path: artifact.path, date: artifact.createdAt))
            }
        }
        for model in context.deletedModelsArray {
            if let artifact = model as? Artifact { superseded.insert(artifact.persistentModelID) }
        }

        var rows = Rows()
        // A task the store has not seen has no saved rows.
        if inserted.contains(where: { $0.persistentModelID == owner }) {
            rows.newest = newest(unsaved, limit: limit)
            return rows
        }
        // Saved rows are read in a context of their own. Asked of `context`
        // with its unsaved changes left out, a fetch writes the stored values
        // over the unsaved ones of every changed row it returns.
        let store = ModelContext(context.container)
        store.autosaveEnabled = false
        var pageSize = max(firstPage, limit)
        while true {
            var descriptor = FetchDescriptor<Artifact>(
                predicate: TaskOwnerPredicate.pick(
                    for: owner,
                    in: store,
                    indexed: TaskOwnerPredicate.artifacts(ownedBy: owner),
                    portable: #Predicate<Artifact> { $0.task?.persistentModelID == owner }
                ),
                sortBy: [SortDescriptor(\.createdAt, order: .reverse), SortDescriptor(\.version, order: .reverse)]
            )
            // A tool write keeps the file it wrote on its row.
            descriptor.propertiesToFetch = [\.path, \.createdAt]
            descriptor.fetchLimit = pageSize
            let page = try store.fetch(descriptor)
            rows.fetchedCount += page.count
            let saved = page
                .filter { !superseded.contains($0.persistentModelID) }
                .map { DatedPath(path: $0.path, date: $0.createdAt) }
            // A full page may leave unread both older rows and rows dated the
            // same as its last one, which the store orders by version rather
            // than path. Only what is newer than its last row is known to come
            // in order.
            let isLastPage = page.count < pageSize
            let horizon = isLastPage ? nil : page.last?.createdAt
            rows.newest = newest(unsaved + saved, limit: limit).filter { row in
                guard let horizon, let date = row.date else { return true }
                return date > horizon
            }
            if rows.newest.count == limit || isLastPage { return rows }
            pageSize *= 8
        }
    }

    /// `rows` and `files` by date, newest first, each path once, at most
    /// `limit`.
    static func newestFirst(
        rows: [DatedPath],
        files: [TaskOutputDiscoveredFile],
        limit: Int = handoffLimit
    ) -> [String] {
        var newest = NewestPaths(limit: limit)
        for row in rows { newest.offer(row) }
        for file in files { newest.offer(DatedPath(path: file.path, date: file.modifiedAt)) }
        return newest.entries.map(\.path)
    }

    private static func newest(_ candidates: [DatedPath], limit: Int) -> [DatedPath] {
        var newest = NewestPaths(limit: limit)
        for candidate in candidates { newest.offer(candidate) }
        return newest.entries
    }

    /// The `limit` newest different paths offered, each at its newest date.
    /// A big folder's files are mostly older than the last entry, and each of
    /// those costs one comparison.
    private struct NewestPaths {
        let limit: Int
        private(set) var entries: [DatedPath] = []

        mutating func offer(_ candidate: DatedPath) {
            guard limit > 0, !candidate.path.isEmpty else { return }
            if entries.count == limit, let last = entries.last, !isNewer(candidate, last) { return }
            if let index = entries.firstIndex(where: { $0.path == candidate.path }) {
                guard isNewer(candidate, entries[index]) else { return }
                entries.remove(at: index)
            }
            let position = entries.firstIndex { isNewer(candidate, $0) } ?? entries.endIndex
            entries.insert(candidate, at: position)
            if entries.count > limit { entries.removeLast() }
        }
    }

    /// Newer first, a date before none, equal dates by path.
    private static func isNewer(_ lhs: DatedPath, _ rhs: DatedPath) -> Bool {
        switch (lhs.date, rhs.date) {
        case let (left?, right?) where left != right: return left > right
        case (.some, .none): return true
        case (.none, .some): return false
        default: return lhs.path < rhs.path
        }
    }
}
