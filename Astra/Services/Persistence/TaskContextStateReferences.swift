import Foundation
import ASTRACore
import ASTRAModels

/// The changed-file and artifact references a context state keeps: the last
/// 50 and 30, built from every recorded change and folder file, and from the
/// artifact rows they need.
extension TaskContextStateManager {
    /// Every file change the task's runs reported, runs by start. Decoded
    /// once per derive: each `fileChanges` read decodes the run's JSON again.
    typealias RecordedFileChange = (run: TaskRun, change: StoredFileChange)

    @MainActor
    static func recordedFileChanges(for task: AgentTask) -> [RecordedFileChange] {
        task.runs
            .sorted { $0.startedAt < $1.startedAt }
            .flatMap { run in run.fileChanges.map { (run: run, change: $0) } }
    }

    /// The keys whose entries survive `suffix(limit)` of a list that gains an
    /// entry at each key's first appearance and only merges into it after.
    ///
    /// The two reference lists below keep their last 50 and 30 entries, but
    /// built a source pointer (a regex pass over its summary) and a merge for
    /// every recorded change, artifact and file in the folder first: 45,000 of
    /// them on one task, to keep 30. Merges never move an entry, so building
    /// only the survivors' entries, from the same items in the same order,
    /// gives the same list. A nil key is an item the list skips.
    private static func survivingKeys(_ keys: [String?], limit: Int) -> Set<String> {
        var seen = Set<String>()
        var order: [String] = []
        for case let key? in keys where seen.insert(key).inserted {
            order.append(key)
        }
        return Set(order.suffix(limit))
    }

    @MainActor
    static func changedFileReferences(
        recordedChanges changes: [RecordedFileChange],
        discoveredFiles: [TaskOutputDiscoveredFile],
        outputs: TaskOutputPathResolver
    ) -> [TaskContextState.ChangedFile] {
        let limit = 50
        let changeKeys = changes.map { outputs.isUserFacing($0.change.path) ? $0.change.path : nil }
        let kept = survivingKeys(changeKeys + discoveredFiles.map(\.path), limit: limit)
        var output: [TaskContextState.ChangedFile] = []
        var indexByPath: [String: Int] = [:]

        for (item, key) in zip(changes, changeKeys) {
            guard let key, kept.contains(key) else { continue }
            let (run, change) = item
            let pointers = [
                sourcePointer(kind: "run", id: run.id.uuidString, summary: "Provider run"),
                sourcePointer(kind: "file_change", id: change.id.uuidString, path: change.path, summary: "\(change.changeType) file change")
            ]
            if let index = indexByPath[key] {
                output[index].changeType = change.changeType
                output[index].sourcePointers = dedupeSourcePointers(output[index].sourcePointers + pointers)
            } else {
                indexByPath[key] = output.count
                output.append(TaskContextState.ChangedFile(
                    path: change.path,
                    changeType: change.changeType,
                    sourcePointers: pointers
                ))
            }
        }
        for file in discoveredFiles where kept.contains(file.path) {
            let pointer = sourcePointer(
                kind: "task_output_file",
                path: file.path,
                summary: "Discovered task output file \(file.relativePath)"
            )
            if let index = indexByPath[file.path] {
                output[index].sourcePointers = dedupeSourcePointers(output[index].sourcePointers + [pointer])
            } else {
                indexByPath[file.path] = output.count
                output.append(TaskContextState.ChangedFile(
                    path: file.path,
                    changeType: "discovered",
                    sourcePointers: [pointer]
                ))
            }
        }
        return Array(output.suffix(limit))
    }

    /// Where an artifact key ranks among the ones the capsule keeps; the
    /// greater is newer.
    private struct ArtifactRank: Comparable {
        /// For a file a run reported changing that is still there: its latest
        /// report's position among every run's reports, runs by start.
        let recorded: Int?
        /// For any other file: its modification date when the folder lists
        /// it, else its newest row's date.
        let date: Date
        let key: String

        static func < (lhs: ArtifactRank, rhs: ArtifactRank) -> Bool {
            switch (lhs.recorded, rhs.recorded) {
            case let (left?, right?): return left < right
            case (nil, .some): return true
            case (.some, nil): return false
            case (nil, nil): return (lhs.date, lhs.key) < (rhs.date, rhs.key)
            }
        }
    }

    /// The task's 30 newest artifact references, oldest first, or nil when
    /// its rows cannot be read.
    ///
    /// The candidates are the task's artifact rows and the files its folder
    /// lists, and a reference merges every row of its file and the folder's
    /// entry, as before. What decides which 30 are kept, and their order, is
    /// what the runs made and the files themselves, never when a row was
    /// written:
    ///
    /// - a file a run reported changing, and that is still there, ranks
    ///   above every other file, by the latest run that reported it;
    /// - another file the folder lists ranks by its modification date;
    /// - another row (a file outside the folder, or gone) ranks by its newest
    ///   row.
    ///
    /// The order used to be rows by date, then folder files without a row,
    /// keeping the last 30 keys by first appearance. A folder file without a
    /// row therefore outranked every row, a later version of a file kept its
    /// first row's place, and removing the row of a file still in the folder
    /// moved that file to the front, ahead of what the latest runs made. A
    /// sweep that registered a whole folder at once (14,383 rows in one
    /// second on one task) decided the capsule for as long as it stayed.
    ///
    /// The rows are not read whole (see `TaskContextArtifactRows`).
    @MainActor
    static func artifactReferences(
        for task: AgentTask,
        recordedChanges: [RecordedFileChange],
        discoveredFiles: [TaskOutputDiscoveredFile],
        outputs: TaskOutputPathResolver
    ) -> [TaskContextState.ArtifactReference]? {
        // A store that cannot answer leaves the references as they were; the
        // next refresh reads them again.
        try? artifactReferences(
            rows: try TaskContextArtifactRows(task: task),
            recordedChanges: recordedChanges,
            discoveredFiles: discoveredFiles,
            outputs: outputs,
            limit: 30
        )
    }

    /// `artifactReferences(for:…)` over the rows `rows` reads. The rows
    /// cost:
    ///
    /// - one fetch of the rows of the files it keeps, by their stored paths,
    ///   and one before it of the files runs reported that the folder does
    ///   not list, which rank first only if they have a row;
    /// - when runs reported fewer files than it keeps, the newest rows, a
    ///   page at a time, until the newest of the rest are known: a row older
    ///   than the last one read cannot outrank anything newer than it.
    ///
    /// A file's rows are found by the paths they may store: the spellings
    /// the normalizer maps onto its key (`storedSpellings`), the path a run
    /// reported, the folder's, and any a page read. A row the app writes
    /// stores its path normalized, and relative ones are read whole
    /// (`TaskContextArtifactRows.held`), so all but a row behind a symlink of
    /// its own, or an absolute path with a `.`, `..` or empty part, are found.
    @MainActor
    static func artifactReferences(
        rows: TaskContextArtifactRows,
        recordedChanges: [RecordedFileChange],
        discoveredFiles: [TaskOutputDiscoveredFile],
        outputs: TaskOutputPathResolver,
        limit: Int
    ) throws -> [TaskContextState.ArtifactReference] {
        let fileKeys: [String?] = discoveredFiles.map { file in
            let key = artifactReferenceKey(file.path)
            return key.isEmpty ? nil : key
        }
        var fileDate: [String: Date] = [:]
        for case let (file, key?) in zip(discoveredFiles, fileKeys) {
            fileDate[key] = max(fileDate[key] ?? .distantPast, file.modifiedAt ?? .distantPast)
        }
        let records = recordedChanges.map { record -> (path: String, key: String) in
            let path = outputs.normalizedPath(record.change.path)
            return (path, artifactReferenceKey(path))
        }

        // A reported file the folder does not list ranks first only if a row
        // the capsule shows names it (and it is still there): its rows are
        // read first. A row names a file by its normalized path, so a file the
        // capsule does not show has no such row.
        var unlistedPaths = Set<String>()
        for (record, entry) in zip(recordedChanges, records)
        where !entry.key.isEmpty && fileDate[entry.key] == nil && outputs.isUserFacingNormalized(entry.path) {
            unlistedPaths.formUnion(outputs.storedSpellings(ofNormalized: entry.key))
            unlistedPaths.insert(record.change.path)
        }
        var savedRows = try rows.savedRows(storedAt: unlistedPaths)
        let keysWithRows = Set((savedRows + rows.held).compactMap { artifactRowEntry($0.path, outputs: outputs).key })
        var latestRecord: [String: Int] = [:]
        for (index, entry) in records.enumerated() {
            // A reported file that is gone ranks with the rest, by its row: the
            // capsule leads with what the runs left, not what they removed.
            guard !entry.key.isEmpty, fileDate[entry.key] != nil
                || (keysWithRows.contains(entry.key) && outputs.fileExists(normalizedPath: entry.path)) else { continue }
            latestRecord[entry.key] = index
        }
        let recorded = latestRecord.sorted { $0.value < $1.value }.map(\.key)

        var kept = Array(recorded.suffix(limit))
        var pagedPaths: [String: Set<String>] = [:]
        if recorded.count < limit {
            // Too few files a run reported: fill with the newest of the rest.
            kept = try newestUnreportedKeys(
                count: limit - recorded.count,
                excluding: Set(recorded),
                fileDate: fileDate,
                rows: rows,
                outputs: outputs,
                pagedPaths: &pagedPaths
            ) + recorded
        }
        let keptSet = Set(kept)

        // Every row of a kept file, by each path its rows may store.
        var keptPaths = Set<String>()
        for key in kept {
            keptPaths.formUnion(outputs.storedSpellings(ofNormalized: key))
            keptPaths.formUnion(pagedPaths[key] ?? [])
        }
        for case let (file, key?) in zip(discoveredFiles, fileKeys) where keptSet.contains(key) {
            keptPaths.insert(file.path)
        }
        for (record, entry) in zip(recordedChanges, records) where keptSet.contains(entry.key) {
            keptPaths.insert(record.change.path)
        }
        savedRows += try rows.savedRows(storedAt: keptPaths.subtracting(unlistedPaths))
        // Oldest first, as the merges below expect; one date by version.
        let keptRows = (savedRows + rows.held)
            .compactMap { row -> (row: TaskContextArtifactRows.Row, path: String, key: String)? in
                let entry = artifactRowEntry(row.path, outputs: outputs)
                guard let key = entry.key, keptSet.contains(key) else { return nil }
                return (row, entry.path, key)
            }
            .enumerated()
            .sorted { lhs, rhs in
                let (left, right) = (lhs.element.row, rhs.element.row)
                if left.createdAt != right.createdAt { return left.createdAt < right.createdAt }
                if left.version != right.version { return left.version < right.version }
                return lhs.offset < rhs.offset
            }
            .map(\.element)
        var references: [String: TaskContextState.ArtifactReference] = [:]

        for (artifact, path, key) in keptRows {
            let pointer = sourcePointer(
                kind: "artifact",
                id: artifact.id.uuidString,
                path: path,
                summary: "Generated artifact"
            )
            let incoming = TaskContextState.ArtifactReference(
                type: ArtifactKind(rawValue: artifact.type).rawValue,
                path: path,
                version: artifact.version,
                isStale: !outputs.fileExists(normalizedPath: path),
                sourcePointers: [pointer]
            )

            if let existing = references[key] {
                let mergedSources = dedupeSourcePointers(existing.sourcePointers + incoming.sourcePointers)
                if incoming.version >= existing.version {
                    references[key] = TaskContextState.ArtifactReference(
                        type: incoming.type,
                        path: incoming.path,
                        version: incoming.version,
                        isStale: incoming.isStale,
                        sourcePointers: mergedSources
                    )
                } else {
                    references[key]?.sourcePointers = mergedSources
                }
            } else {
                references[key] = incoming
            }
        }

        for (file, key) in zip(discoveredFiles, fileKeys) {
            guard let key, keptSet.contains(key) else { continue }
            let pointer = sourcePointer(
                kind: "task_output_file",
                path: file.path,
                summary: "Discovered task output artifact \(file.relativePath)"
            )
            if let existing = references[key] {
                references[key]?.sourcePointers = dedupeSourcePointers(existing.sourcePointers + [pointer])
            } else {
                references[key] = TaskContextState.ArtifactReference(
                    type: file.type,
                    path: file.path,
                    version: 1,
                    isStale: false,
                    sourcePointers: [pointer]
                )
            }
        }
        return kept.compactMap { references[$0] }
    }

    /// A row's normalized path, and its key when the capsule shows it.
    @MainActor
    private static func artifactRowEntry(
        _ storedPath: String, outputs: TaskOutputPathResolver
    ) -> (path: String, key: String?) {
        let path = outputs.normalizedPath(storedPath)
        guard outputs.isUserFacingNormalized(path) else { return (path, nil) }
        let key = artifactReferenceKey(path)
        return (path, key.isEmpty ? nil : key)
    }

    /// The `count` newest keys no run reported, oldest first: a folder file
    /// at its modification date, any other row's file at its newest row.
    ///
    /// Rows are read newest first, in pages that grow, until `count` keys
    /// are newer than the last row read: a key not read has no row newer than
    /// it. Rows of that last date may still be unread, so a key of that date
    /// waits for the next page. `pagedPaths` gains the stored paths read per
    /// key.
    @MainActor
    private static func newestUnreportedKeys(
        count: Int,
        excluding recorded: Set<String>,
        fileDate: [String: Date],
        rows: TaskContextArtifactRows,
        outputs: TaskOutputPathResolver,
        pagedPaths: inout [String: Set<String>]
    ) throws -> [String] {
        let files = fileDate
            .filter { !recorded.contains($0.key) }
            .map { ArtifactRank(recorded: nil, date: $0.value, key: $0.key) }
        var pageSize = max(64, count)
        while true {
            let page = try rows.newestSavedRows(count: pageSize)
            var newestRow: [String: Date] = [:]
            let read = page.rows + rows.held.map { TaskContextArtifactRows.DatedPath(path: $0.path, createdAt: $0.createdAt) }
            for row in read {
                // A folder file ranks by its own date, whatever its rows say.
                guard let key = artifactRowEntry(row.path, outputs: outputs).key,
                      fileDate[key] == nil, !recorded.contains(key) else { continue }
                newestRow[key] = max(newestRow[key] ?? .distantPast, row.createdAt)
                pagedPaths[key, default: []].insert(row.path)
            }
            var newest = NewestRanks(limit: count)
            for rank in files { newest.offer(rank, newerThan: page.horizon) }
            for (key, date) in newestRow {
                newest.offer(ArtifactRank(recorded: nil, date: date, key: key), newerThan: page.horizon)
            }
            if newest.ranks.count == count || page.horizon == nil { return newest.ranks.map(\.key) }
            pageSize *= 8
        }
    }

    /// The `limit` greatest ranks offered that are newer than a horizon,
    /// least first. A big folder's files mostly fall below the least kept
    /// one, and each costs one comparison.
    private struct NewestRanks {
        let limit: Int
        private(set) var ranks: [ArtifactRank] = []

        init(limit: Int) { self.limit = limit }

        mutating func offer(_ rank: ArtifactRank, newerThan horizon: Date?) {
            if let horizon, rank.date <= horizon { return }
            if ranks.count == limit, let least = ranks.first, rank < least { return }
            let position = ranks.firstIndex { rank < $0 } ?? ranks.endIndex
            ranks.insert(rank, at: position)
            if ranks.count > limit { ranks.removeFirst() }
        }
    }

    private static func artifactReferenceKey(_ path: String) -> String {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        guard trimmed.hasPrefix("/") else { return trimmed }
        // Normalized and walked paths arrive standardized already; the URL
        // round trip was a quarter of the apply on a 30,000-file folder.
        guard !FilePathForm.isStandardizedAbsolute(trimmed) else { return trimmed }
        return URL(fileURLWithPath: trimmed).standardizedFileURL.path
    }
}
