import Foundation
import SwiftData
import ASTRACore
import ASTRAModels
import ASTRAPersistence

/// The files of a workspace. A test gives its own.
protocol WorkspaceFilesSource: Sendable {
    /// What an earlier read left, without touching the disk for the files.
    func cachedFiles(in places: WorkspaceFilesPlaces) async -> WorkspaceFileIndexSnapshot?
    func files(in places: WorkspaceFilesPlaces) async -> WorkspaceFileIndexSnapshot
}

/// The index of the files of a workspace, with its limits and its cache.
struct WorkspaceFilesIndexSource: WorkspaceFilesSource {
    var store: WorkspaceFileIndexStore = .shared

    func cachedFiles(in places: WorkspaceFilesPlaces) async -> WorkspaceFileIndexSnapshot? {
        let roots = await WorkspaceFilesReader.roots(of: places)
        return await store.cachedSnapshot(roots: roots, includeHidden: places.includeHidden)
    }

    func files(in places: WorkspaceFilesPlaces) async -> WorkspaceFileIndexSnapshot {
        let roots = await WorkspaceFilesReader.roots(of: places)
        return await store.refreshedSnapshot(roots: roots, includeHidden: places.includeHidden)
    }
}

/// What the open task adds to the tree.
struct WorkspaceFilesTaskPlaces: Equatable, Sendable {
    /// The task's own folder, its results and its inputs.
    var roots: [WorkspaceFileRoot] = []
    /// Folders of the workspace that this task can read and not change.
    var readOnlyPaths: Set<String> = []
}

/// Reads folders and saved rows away from the main actor.
enum WorkspaceFilesReader {
    /// The folders that exist, as `WorkspaceFileIndexService.roots` describes
    /// them. That one takes the model, and asks the disk on the actor of the
    /// model; the values have to be the same, because they are the cache's key.
    static func roots(of places: WorkspaceFilesPlaces) async -> [WorkspaceFileRoot] {
        await Task.detached(priority: .userInitiated) { existingRoots(of: places) }.value
    }

    static func existingRoots(
        of places: WorkspaceFilesPlaces, fileManager: FileManager = .default
    ) -> [WorkspaceFileRoot] {
        WorkspacePathPresentation.descriptors(
            primaryPath: places.primaryPath, additionalPaths: places.additionalPaths
        ).compactMap { folder in
            var isDirectory = ObjCBool(false)
            guard fileManager.fileExists(atPath: folder.path, isDirectory: &isDirectory) else { return nil }
            let kind: WorkspaceFileRoot.Kind = folder.role == .primary ? .primary : .additional
            return WorkspaceFileRoot(
                id: WorkspaceFilesFolder.id(kind: kind, path: folder.path),
                kind: kind,
                title: folder.title,
                path: folder.path,
                isDirectory: isDirectory.boolValue,
                subtitle: folder.subtitle,
                roleLabel: folder.roleLabel,
                isGitRepository: WorkspacePathPresentation.isGitRepository(at: folder.path, fileManager: fileManager)
            )
        }
    }

    /// Nil when it was cancelled or the task went away meanwhile.
    @MainActor
    static func taskPlaces(of task: AgentTask, in workspace: Workspace) async -> WorkspaceFilesTaskPlaces? {
        guard task.isLive, workspace.isLive, let context = task.modelContext else { return nil }
        let request = TaskRelatedOutputFoldersReader.request(for: task, workspace: workspace, in: context)
        let container = context.container
        let read = Task.detached(priority: .userInitiated) { () -> WorkspaceFilesTaskPlaces? in
            let context = ModelContext(container)
            context.autosaveEnabled = false
            return try taskPlaces(for: request, modelContext: context)
        }
        do {
            return try await withTaskCancellationHandler { try await read.value } onCancel: { read.cancel() }
        } catch is CancellationError {
            return nil
        } catch {
            AppLogger.error("The files of a task could not be listed: \(error.localizedDescription)", category: "UI")
            return nil
        }
    }

    /// `modelContext` is a fresh one, away from the main actor.
    static func taskPlaces(
        for request: TaskRelatedOutputFoldersReader.Request, modelContext: ModelContext
    ) throws -> WorkspaceFilesTaskPlaces? {
        let owner = request.owner
        var query = FetchDescriptor<AgentTask>(predicate: #Predicate { $0.persistentModelID == owner })
        query.fetchLimit = 1
        guard let task = try modelContext.fetch(query).first else { return nil }
        let results = try TaskRelatedOutputFoldersReader.folders(for: request, modelContext: modelContext)
        try Task.checkCancellation()
        return WorkspaceFilesTaskPlaces(
            roots: WorkspaceFileIndexService.roots(workspace: nil, task: task, legacyOutputFolders: results),
            readOnlyPaths: Set(TaskWorkspaceAccess(task: task).runtimeReadOnlyWorkspacePaths
                .map(WorkspacePathPresentation.standardizedPath))
        )
    }

    /// With the reader that does not move an old file: the composer can be
    /// reading, and moving, the same one.
    static func servers(workspacePath: String) async -> [SSHConnection] {
        guard !workspacePath.isEmpty else { return [] }
        return await Task.detached(priority: .userInitiated) {
            SSHConnectionManager.loadForExport(workspacePath: workspacePath)
        }.value
    }
}
