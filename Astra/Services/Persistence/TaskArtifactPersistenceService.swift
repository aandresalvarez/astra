import Foundation
import SwiftData
import ASTRAModels
import ASTRACore

public struct TaskArtifactReconciliationSummary {
    public init(discoveredFiles: [TaskOutputDiscoveredFile], createdArtifacts: [Artifact], normalizedArtifacts: [Artifact], normalizedArtifactKinds: [Artifact], duplicateArtifacts: [Artifact], currentArtifacts: [Artifact], staleArtifacts: [Artifact], unregisteredFileCount: Int = 0, overLimitFileCount: Int = 0) {
        self.discoveredFiles = discoveredFiles
        self.createdArtifacts = createdArtifacts
        self.normalizedArtifacts = normalizedArtifacts
        self.normalizedArtifactKinds = normalizedArtifactKinds
        self.duplicateArtifacts = duplicateArtifacts
        self.currentArtifacts = currentArtifacts
        self.staleArtifacts = staleArtifacts
        self.unregisteredFileCount = unregisteredFileCount
        self.overLimitFileCount = overLimitFileCount
    }

    public enum Status: String {
        case unchanged
        case artifactsChanged
        case staleArtifacts
        case duplicateArtifacts
    }

    public var discoveredFiles: [TaskOutputDiscoveredFile]
    public var createdArtifacts: [Artifact]
    public var normalizedArtifacts: [Artifact]
    public var normalizedArtifactKinds: [Artifact]
    public var duplicateArtifacts: [Artifact]
    public var currentArtifacts: [Artifact]
    public var staleArtifacts: [Artifact]
    /// Discovered files this reconcile left without a row: files the run is
    /// not on record as writing, and the ones past the ceiling.
    public var unregisteredFileCount: Int
    /// Files the registration covered that its limit left without a row.
    public var overLimitFileCount: Int

    public var didChangeArtifactRows: Bool {
        !createdArtifacts.isEmpty || !normalizedArtifacts.isEmpty || !normalizedArtifactKinds.isEmpty
    }

    public var status: Status {
        if !duplicateArtifacts.isEmpty {
            return .duplicateArtifacts
        }
        if !staleArtifacts.isEmpty {
            return .staleArtifacts
        }
        if didChangeArtifactRows {
            return .artifactsChanged
        }
        return .unchanged
    }

    public var auditFields: [String: String] {
        [
            "result": status.rawValue,
            "discovered_file_count": String(discoveredFiles.count),
            "created_artifact_count": String(createdArtifacts.count),
            "normalized_artifact_count": String(normalizedArtifacts.count),
            "normalized_artifact_kind_count": String(normalizedArtifactKinds.count),
            "duplicate_artifact_count": String(duplicateArtifacts.count),
            "current_artifact_count": String(currentArtifacts.count),
            "stale_artifact_count": String(staleArtifacts.count),
            "unregistered_file_count": String(unregisteredFileCount),
            "over_limit_file_count": String(overLimitFileCount)
        ]
    }
}

@MainActor
public enum TaskArtifactPersistenceService {
    @discardableResult
    public static func reconcileTaskOutputArtifacts(
        for task: AgentTask,
        registering registration: TaskArtifactRegistration,
        modelContext: ModelContext? = nil,
        fileManager: FileManager = .default
    ) -> TaskArtifactReconciliationSummary {
        reconcileTaskOutputArtifacts(
            TaskOutputDiscovery.files(for: task, fileManager: fileManager),
            for: task,
            registering: registration,
            modelContext: modelContext,
            fileManager: fileManager
        )
    }

    /// Brings the task's rows in line with `files`. `files` is the whole
    /// listing and is reported whole; only what `registration` selects from it
    /// gets a new row.
    ///
    /// Reads only the rows it needs, whatever the task's history: the rows of
    /// the files `registration` selects, which it also normalizes and stats,
    /// the rows dated in the registration's budget window, and whether a
    /// listed file has a row at all. Rows of files that are neither selected
    /// nor listed are not read, so the summary's current, stale, duplicate and
    /// normalized rows are those of the selected files and the rows it adds.
    @discardableResult
    public static func reconcileTaskOutputArtifacts(
        _ files: [TaskOutputDiscoveredFile],
        for task: AgentTask,
        registering registration: TaskArtifactRegistration,
        modelContext: ModelContext? = nil,
        fileManager: FileManager = .default
    ) -> TaskArtifactReconciliationSummary {
        // Only the registration's own files are normalized: that resolves
        // symlinks, one lookup per file, and the listing is the whole folder.
        var candidates: [(file: TaskOutputDiscoveredFile, path: String)] = []
        var candidateSpellings = Set<String>()
        let relativeRoots = TaskArtifactRowLookup.relativeRoots(of: task)
        for file in registration.candidates(from: files, task: task) {
            let path = normalizedPath(file.path, task: task)
            guard !path.isEmpty else { continue }
            candidates.append((file, path))
            candidateSpellings.formUnion(
                TaskArtifactRowLookup.storedSpellings(of: path, listedAs: file.path, relativeTo: relativeRoots)
            )
        }

        var normalizedArtifacts: [Artifact] = []
        var normalizedArtifactKinds: [Artifact] = []
        var seenPaths = Set<String>()
        var highestVersionByPath: [String: Int] = [:]
        var artifactsByNormalizedPath: [String: [Artifact]] = [:]
        // What earlier reconciles of the same run already added: the rows
        // dated inside its budget window, and below, the rows dated after it
        // that are for the run's own files.
        let budgetWindow = registration.budgetWindow(task: task)
        var spentRowCount = budgetWindow.map { TaskArtifactRowLookup.rowCount(of: task, createdIn: $0) } ?? 0
        var pathsWithLaterRows = Set<String>()

        // The rows of the candidates' files, under any spelling a row of
        // theirs can carry; each is normalized below, as it always was.
        let candidateRows = TaskArtifactRowLookup.rows(of: task, storedAt: candidateSpellings)
        for artifact in candidateRows {
            let path = normalizedPath(artifact.path, task: task)
            if let budgetWindow, artifact.createdAt >= budgetWindow.upperBound, !path.isEmpty {
                pathsWithLaterRows.insert(path)
            }
            if artifact.path != path {
                artifact.path = path
                normalizedArtifacts.append(artifact)
            }
            let kind = ArtifactKind(rawValue: artifact.type)
            if artifact.type != kind.rawValue {
                artifact.type = kind.rawValue
                normalizedArtifactKinds.append(artifact)
            }
            artifactsByNormalizedPath[path, default: []].append(artifact)
            if !path.isEmpty {
                seenPaths.insert(path)
                highestVersionByPath[path] = max(highestVersionByPath[path] ?? 0, artifact.version)
            }
        }

        // Insert new rows without an inverse first: inserting a child that
        // already references this task traverses its entire existing graph.
        let insertionContext = modelContext ?? task.modelContext
        var created: [Artifact] = []
        // A candidate that has a row is remembered by the spelling the
        // listing gave it.
        var registeredListedPaths = Set<String>()
        var rowless: [(file: TaskOutputDiscoveredFile, path: String)] = []
        var rowlessPaths = Set<String>()
        for (file, path) in candidates {
            guard !seenPaths.contains(path) else {
                registeredListedPaths.insert(file.path)
                // Dated after the window, for one of the run's files: a row
                // the run's own delayed settlement added once a later run
                // had started, or that later run's row for the same file.
                // Either way the file is registered and its slot is taken.
                if pathsWithLaterRows.remove(path) != nil { spentRowCount += 1 }
                continue
            }
            if rowlessPaths.insert(path).inserted { rowless.append((file, path)) }
        }

        var remainingRowCount = max(0, registration.limit - spentRowCount)
        var overLimitFileCount = 0
        for (file, path) in rowless {
            guard remainingRowCount > 0 else {
                overLimitFileCount += 1
                continue
            }
            remainingRowCount -= 1
            seenPaths.insert(path)
            registeredListedPaths.insert(file.path)

            let artifact = Artifact(
                task: nil,
                type: file.kind.rawValue,
                path: path,
                version: (highestVersionByPath[path] ?? 0) + 1
            )
            insertionContext?.insert(artifact)
            created.append(artifact)
            highestVersionByPath[path] = artifact.version
            artifactsByNormalizedPath[path, default: []].append(artifact)
        }

        // A candidate was matched to its row by normalized path above. Every
        // other listed file comes from the folder walk, which spells a path
        // the way a normalized row does, so it is not resolved a second time;
        // its row is looked up under that spelling and the others a row of
        // the file can store, as a candidate's is.
        var unanswered: [String: Set<String>] = [:]
        for file in files where !registeredListedPaths.contains(file.path) && !seenPaths.contains(file.path) {
            unanswered[file.path] = TaskArtifactRowLookup.storedSpellings(of: file.path, relativeTo: relativeRoots)
        }
        let storedUnanswered = TaskArtifactRowLookup.storedPaths(
            of: task,
            among: unanswered.values.reduce(into: Set<String>()) { $0.formUnion($1) }
        )
        let unregisteredFileCount = files.reduce(into: 0) { count, file in
            if let spellings = unanswered[file.path], spellings.isDisjoint(with: storedUnanswered) { count += 1 }
        }

        // Update the growing to-many relationship once, after the new rows
        // have identities in the context. SwiftData establishes their inverse
        // links here; no child insertion needs to traverse the task graph.
        if !created.isEmpty {
            task.artifacts.append(contentsOf: created)
            if let insertionContext, task.modelContext != insertionContext {
                insertionContext.insert(task)
            }
        }

        // One `fileExists` per row read above or added, and none for the
        // task's other rows.
        var current: [Artifact] = []
        var stale: [Artifact] = []
        for artifact in candidateRows + created {
            if artifactExists(artifact, fileManager: fileManager) {
                current.append(artifact)
            } else {
                stale.append(artifact)
            }
        }

        let summary = TaskArtifactReconciliationSummary(
            discoveredFiles: files,
            createdArtifacts: created,
            normalizedArtifacts: normalizedArtifacts,
            normalizedArtifactKinds: normalizedArtifactKinds,
            duplicateArtifacts: duplicateArtifacts(groupedByNormalizedPath: artifactsByNormalizedPath),
            currentArtifacts: current,
            staleArtifacts: stale,
            unregisteredFileCount: unregisteredFileCount,
            overLimitFileCount: overLimitFileCount
        )
        AuditLoggingSeam.required.audit(
            .runtimePersistenceSummary,
            category: "Worker",
            taskID: task.id,
            fields: summary.auditFields,
            level: summary.status == .unchanged && summary.overLimitFileCount == 0 ? .debug : .info
        )
        // Once per reconcile, not per row: the view recomputes on this.
        if summary.didChangeArtifactRows {
            TaskArtifactChangeNotifier.post(taskID: task.id)
        }
        return summary
    }

    @discardableResult
    public static func persistFileChangeArtifact(
        _ change: StoredFileChange,
        for task: AgentTask,
        modelContext: ModelContext? = nil
    ) -> Artifact? {
        let path = normalizedPath(change.path, task: task)
        guard !path.isEmpty,
              shouldPersistFileChangeArtifact(path, for: task) else { return nil }
        // The next version of this one path, from its rows alone.
        let spellings = TaskArtifactRowLookup.storedSpellings(
            of: path,
            relativeTo: TaskArtifactRowLookup.relativeRoots(of: task)
        )
        let artifact = Artifact(
            task: nil,
            type: artifactKind(for: change).rawValue,
            path: path,
            content: change.content,
            version: TaskArtifactRowLookup.highestVersion(storedAt: spellings, in: task) + 1
        )
        insertArtifact(artifact, into: task, modelContext: modelContext)
        TaskArtifactChangeNotifier.post(taskID: task.id)
        return artifact
    }

    /// A new row is not in the list yet, so it is appended without looking
    /// for it there first.
    private static func insertArtifact(_ artifact: Artifact, into task: AgentTask, modelContext: ModelContext?) {
        (modelContext ?? task.modelContext)?.insert(artifact)
        task.artifacts.append(artifact)
    }

    private static func normalizedPath(_ path: String, task: AgentTask) -> String {
        TaskArtifactPathNormalizer.normalizedPath(path, task: task)
    }

    private static func shouldPersistFileChangeArtifact(_ path: String, for task: AgentTask) -> Bool {
        let access = TaskWorkspaceAccess(task: task)
        if let relative = TaskOutputArtifactPathPolicy.relativePath(path, under: access.taskFolder) {
            return TaskOutputArtifactPathPolicy.displayableUserArtifactRelativePath(
                relative,
                context: .taskFolder
            ) != nil
        }
        if let relative = TaskOutputArtifactPathPolicy.relativePath(path, under: access.effectiveWorkspacePath) {
            return TaskOutputArtifactPathPolicy.displayableUserArtifactRelativePath(
                relative,
                context: .workspace
            ) != nil
        }
        return true
    }

    private static func duplicateArtifacts(
        groupedByNormalizedPath grouped: [String: [Artifact]]
    ) -> [Artifact] {
        // The key is already the normalized path, which is what the emptiness
        // test used to recompute off the first member of each group.
        grouped.flatMap { path, artifacts -> [Artifact] in
            guard !path.isEmpty else { return [] }
            let sorted = artifacts.sorted {
                if $0.version == $1.version {
                    return $0.createdAt < $1.createdAt
                }
                return $0.version < $1.version
            }
            return Array(sorted.dropFirst())
        }
    }

    private static func artifactExists(_ artifact: Artifact, fileManager: FileManager) -> Bool {
        fileManager.fileExists(atPath: artifact.path)
    }

    private static func artifactKind(for change: StoredFileChange) -> ArtifactKind {
        let pathKind = ArtifactKind.forPath(change.path)
        guard pathKind != .file else {
            switch change.kind {
            case .write, .edit, .discovered, .modified, .removed, .unknown:
                return .file
            }
        }
        return pathKind
    }
}
