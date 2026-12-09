import Foundation
import ASTRACore
import ASTRAModels

/// The changed-file and artifact references a context state keeps: the last
/// 50 and 30, built from every recorded change, artifact and folder file.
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

    /// The task's 30 newest artifact references, oldest first.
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
    @MainActor
    static func artifactReferences(
        for task: AgentTask,
        recordedChanges: [RecordedFileChange],
        discoveredFiles: [TaskOutputDiscoveredFile],
        outputs: TaskOutputPathResolver
    ) -> [TaskContextState.ArtifactReference] {
        let limit = 30
        // Each date read once, then sorted on the same comparisons: reading
        // `createdAt` inside the comparator paid a SwiftData getter per
        // comparison on 15,702 artifacts.
        let keyed: [(artifact: Artifact, createdAt: Date)] = task.artifacts.map { ($0, $0.createdAt) }
        let rows = keyed.sorted { $0.createdAt < $1.createdAt }
        let rowEntries: [(path: String, key: String?)] = rows.map { row in
            let path = outputs.normalizedPath(row.artifact.path)
            guard outputs.isUserFacingNormalized(path) else { return (path, nil) }
            let key = artifactReferenceKey(path)
            return (path, key.isEmpty ? nil : key)
        }
        let fileKeys: [String?] = discoveredFiles.map { file in
            let key = artifactReferenceKey(file.path)
            return key.isEmpty ? nil : key
        }
        let kept = keptArtifactKeys(
            rows: zip(rows, rowEntries).map { ($0.createdAt, $1.key) },
            files: zip(discoveredFiles, fileKeys).map { ($0.modifiedAt, $1) },
            recordedChanges: recordedChanges,
            outputs: outputs,
            limit: limit
        )
        let keptSet = Set(kept)
        var references: [String: TaskContextState.ArtifactReference] = [:]

        for (row, entry) in zip(rows, rowEntries) {
            guard let key = entry.key, keptSet.contains(key) else { continue }
            let artifact = row.artifact
            let path = entry.path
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

    /// The `limit` newest artifact keys, oldest first; see
    /// `artifactReferences`. A nil key is an item the capsule skips.
    @MainActor
    private static func keptArtifactKeys(
        rows: [(createdAt: Date, key: String?)],
        files: [(modifiedAt: Date?, key: String?)],
        recordedChanges: [RecordedFileChange],
        outputs: TaskOutputPathResolver,
        limit: Int
    ) -> [String] {
        // Rows arrive oldest first, so the last date per key is its newest.
        var newestRow: [String: Date] = [:]
        for case let (createdAt, key?) in rows { newestRow[key] = createdAt }
        var fileDate: [String: Date] = [:]
        for case let (modifiedAt, key?) in files {
            fileDate[key] = max(fileDate[key] ?? .distantPast, modifiedAt ?? .distantPast)
        }
        var latestRecord: [String: Int] = [:]
        for (index, record) in recordedChanges.enumerated() {
            let path = outputs.normalizedPath(record.change.path)
            let key = artifactReferenceKey(path)
            // A reported file that is gone ranks with the rest, by its row: the
            // capsule leads with what the runs left, not what they removed.
            guard !key.isEmpty, fileDate[key] != nil
                || (newestRow[key] != nil && outputs.fileExists(normalizedPath: path)) else { continue }
            latestRecord[key] = index
        }
        let recorded = latestRecord.sorted { $0.value < $1.value }.map(\.key)
        guard recorded.count < limit else { return Array(recorded.suffix(limit)) }
        // Too few files a run reported: fill with the newest of the rest.
        let others = Set(newestRow.keys).union(fileDate.keys).subtracting(recorded)
        let ranked = others
            .map { ArtifactRank(recorded: nil, date: fileDate[$0] ?? newestRow[$0] ?? .distantPast, key: $0) }
            .sorted()
            .suffix(limit - recorded.count)
            .map(\.key)
        return ranked + recorded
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
