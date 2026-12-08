import Foundation
import SwiftData
import ASTRAModels
import ASTRAPersistence

/// A task's legacy output folders (`TaskRelatedOutputFolders`), read off the
/// main actor for the Files shelf.
///
/// The scan reads every artifact path and every run's file changes. On a long
/// task that is tens of thousands of rows and megabytes of JSON, and the shelf
/// asked for it on the main actor on every open and scope change: about 1 s
/// for the regex and folder checks alone on a task with 30,000 rows, before
/// SwiftData loaded them. Saved rows are read here with a fresh context, and
/// only the columns the scan reads. A fresh context cannot see what the main
/// context has not saved, so `request(for:workspace:in:)` collects those rows
/// first, as `TaskStoredArtifactPathsReader` does. Between them the texts are
/// the ones `legacyOutputFolders(for:workspace:)` scans, and its answer is
/// de-duplicated and sorted, so the read order does not change it.
enum TaskRelatedOutputFoldersReader {
    struct Request: Sendable {
        var owner: PersistentIdentifier
        var taskID: UUID
        /// Nil when the task has no workspace: then there are no folders.
        var workspacePath: String?
        var fieldTexts: [String]
        var pendingArtifacts: TaskStoredArtifactPathsReader.Pending
        var pendingRuns: PendingRuns
    }

    /// What the main context holds unsaved, beyond what
    /// `TaskStoredArtifactPathsReader.pending` collects.
    ///
    /// Until it is saved, a deleted row is still in `task.runs` and
    /// `task.artifacts` on the main context, so the scan there still reads it.
    /// Its paths are kept here for the same answer.
    struct PendingRuns: Sendable {
        /// The stored file changes of the task's inserted, changed and deleted
        /// runs, copied raw: decoding them is the detached reader's work.
        var fileChangesJSON: [String] = []
        /// The paths of the task's deleted artifacts.
        var changePaths: [String] = []
        /// Saved runs whose stored changes are replaced by `changePaths`.
        var superseded: Set<PersistentIdentifier> = []
    }

    /// Costs the task's own fields and the rows the context holds unsaved.
    @MainActor
    static func request(for task: AgentTask, workspace: Workspace?, in context: ModelContext) -> Request {
        let owner = task.persistentModelID
        var runs = PendingRuns()
        for model in context.insertedModelsArray + context.changedModelsArray + context.deletedModelsArray {
            guard let run = model as? TaskRun else { continue }
            runs.superseded.insert(run.persistentModelID)
            if run.task?.persistentModelID == owner {
                runs.fileChangesJSON.append(run.fileChangesJSON)
            }
        }
        for model in context.deletedModelsArray {
            if let artifact = model as? Artifact, artifact.task?.persistentModelID == owner {
                runs.changePaths.append(artifact.path)
            }
        }
        return Request(
            owner: owner,
            taskID: task.id,
            workspacePath: (task.workspace ?? workspace)?.primaryPath,
            fieldTexts: TaskRelatedOutputFolders.fieldTexts(for: task),
            pendingArtifacts: TaskStoredArtifactPathsReader.pending(ownedBy: owner, in: context),
            pendingRuns: runs
        )
    }

    /// Reads the saved rows from a fresh context of `container` in a detached
    /// task, then scans. Throws `CancellationError` when cancelled.
    static func folders(
        for request: Request,
        container: ModelContainer,
        fileManager: FileManager = .default
    ) async throws -> [String] {
        guard request.workspacePath != nil else { return [] }
        let read = Task.detached(priority: .userInitiated) {
            let context = ModelContext(container)
            context.autosaveEnabled = false
            return try folders(for: request, modelContext: context, fileManager: fileManager)
        }
        return try await withTaskCancellationHandler { try await read.value } onCancel: { read.cancel() }
    }

    /// The scan over saved rows from `modelContext`, which should be a fresh
    /// context off the main actor, and the request's unsaved rows.
    static func folders(
        for request: Request,
        modelContext: ModelContext,
        fileManager: FileManager = .default
    ) throws -> [String] {
        guard let workspacePath = request.workspacePath else { return [] }
        var texts = request.fieldTexts
        let owner = request.owner
        var runs = FetchDescriptor<TaskRun>(predicate: TaskOwnerPredicate.pick(
            for: owner,
            in: modelContext,
            indexed: TaskOwnerPredicate.runs(ownedBy: owner),
            portable: #Predicate<TaskRun> { $0.task?.persistentModelID == owner }
        ))
        runs.propertiesToFetch = [\.fileChangesJSON]
        try modelContext.enumerate(runs, batchSize: 64) { run in
            try Task.checkCancellation()
            guard !request.pendingRuns.superseded.contains(run.persistentModelID) else { return }
            texts += changePaths(fromJSON: run.fileChangesJSON)
        }
        for json in request.pendingRuns.fileChangesJSON {
            try Task.checkCancellation()
            texts += changePaths(fromJSON: json)
        }
        texts += request.pendingRuns.changePaths
        texts += try TaskStoredArtifactPathsReader.paths(
            ownedBy: owner,
            pending: request.pendingArtifacts,
            modelContext: modelContext
        )
        guard let folders = TaskRelatedOutputFolders.legacyOutputFolders(
            workspacePath: workspacePath,
            taskID: request.taskID,
            texts: texts,
            fileManager: fileManager,
            isCancelled: { Task.isCancelled }
        ) else { throw CancellationError() }
        return folders
    }

    /// The paths of `TaskRun.fileChanges` for a copy of a run's JSON: the
    /// changes its tools reported, without the observed folder differences.
    static func changePaths(fromJSON json: String) -> [String] {
        ((try? TaskRun.decodedFileChanges(from: json).get()) ?? [])
            .filter { !$0.kind.isObserved }
            .map(\.path)
    }

    /// The Files shelf's roots, with the history scan done off the main actor.
    /// Nil when cancelled or when the task went away meanwhile. A task with no
    /// context has nothing saved to read, and a read that fails for another
    /// reason falls back to the scan on the main actor, so the shelf never
    /// lists fewer roots than it did.
    @MainActor
    static func shelfRoots(workspace: Workspace?, task: AgentTask) async -> [WorkspaceFileRoot]? {
        guard !task.isDeleted else { return nil }
        guard let context = task.modelContext else {
            return WorkspaceFileIndexService.roots(workspace: workspace, task: task)
        }
        let request = request(for: task, workspace: workspace, in: context)
        let folders: [String]?
        do {
            folders = try await self.folders(for: request, container: context.container)
        } catch is CancellationError {
            return nil
        } catch {
            AppLogger.error("Task output folders could not be read off the main actor: \(error.localizedDescription)",
                category: "UI")
            folders = nil
        }
        guard !Task.isCancelled, !task.isDeleted, task.modelContext != nil else { return nil }
        guard let folders else { return WorkspaceFileIndexService.roots(workspace: workspace, task: task) }
        return WorkspaceFileIndexService.roots(workspace: workspace, task: task, legacyOutputFolders: folders)
    }
}
