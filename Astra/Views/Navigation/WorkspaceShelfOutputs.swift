import Foundation
import Observation
import SwiftData
import ASTRACore
import ASTRAModels
import ASTRAPersistence

/// The newest files that the open task made, or that the last tasks of the
/// workspace made. It reads them as the list of outputs beside a task does, away
/// from the main actor.
@MainActor
@Observable
final class WorkspaceShelfOutputs {
    struct Row: Equatable, Identifiable, Sendable {
        let path: String

        var symbolName: String {
            WorkspaceShelfFileRule.isPage(path)
                ? WorkspaceShelfTab.browser.symbolName
                : ShelfTextDocumentKind.infer(from: URL(fileURLWithPath: path)).systemImage
        }
        var id: String { path }
        var name: String { (path as NSString).lastPathComponent }
        /// The end of the path of its folder: two names tell where a file is.
        var folder: String {
            (path as NSString).deletingLastPathComponent.split(separator: "/").suffix(2).joined(separator: "/")
        }
    }

    /// When the list is read again: for another task or workspace, and when a
    /// run starts or ends. Not for `updatedAt`, which changes with each piece of
    /// a streamed answer and would stop every read before its end.
    struct Key: Equatable, Sendable {
        let task: TaskAttachmentHistoryScope?
        let status: String?
        let workspaceID: UUID?

        init(task: AgentTask?, workspace: Workspace?) {
            let task = task?.isLive == true ? task : nil
            self.task = task.map(TaskAttachmentHistoryScope.init(task:))
            status = task?.status.rawValue
            workspaceID = workspace?.isLive == true ? workspace?.id : nil
        }
    }

    nonisolated static let rowLimit = 6
    /// How many of the last tasks count for a workspace. Each one is a walk
    /// through its folder and its runs.
    nonisolated static let taskLimit = 3

    private(set) var rows: [Row] = []
    @ObservationIgnored private var shown: Key?

    /// What a read needs from one task.
    private struct Source: Sendable {
        let scope: TaskAttachmentHistoryScope
        let inputs: [String]
        let taskFolder: String
        let workspacePath: String

        init(_ task: AgentTask) {
            let access = TaskWorkspaceAccess(task: task)
            scope = TaskAttachmentHistoryScope(task: task)
            inputs = task.inputs
            taskFolder = access.taskFolder
            workspacePath = access.effectiveWorkspacePath
        }
    }

    func load(_ key: Key, container: ModelContainer) async {
        // Files of one task must not stand under the name of another, not even
        // while this reads. A new status is still the same task.
        if shown?.task != key.task || shown?.workspaceID != key.workspaceID, !rows.isEmpty { rows = [] }
        shown = key
        let read = Task.detached(priority: .userInitiated) { () throws -> [Row] in
            let context = ModelContext(container)
            context.autosaveEnabled = false
            // The folder of a task is on disk, so it is looked up here too.
            return try Self.rows(of: Self.tasks(for: key, in: context).map(Source.init), in: context)
        }
        do {
            let found = try await withTaskCancellationHandler { try await read.value } onCancel: { read.cancel() }
            guard !Task.isCancelled else { return }
            if rows != found { rows = found }
        } catch is CancellationError {
            return
        } catch {
            AppLogger.error("Outputs for a new shelf tab could not be read: \(error.localizedDescription)", category: "UI")
        }
    }

    private nonisolated static func tasks(for key: Key, in context: ModelContext) throws -> [AgentTask] {
        if let scope = key.task {
            let taskID = scope.taskID
            // Imported copies can share the portable ID.
            return try context.fetch(FetchDescriptor<AgentTask>(predicate: #Predicate { $0.id == taskID }))
                .filter { $0.persistentModelID == scope.ownerID }
        }
        guard let workspaceID = key.workspaceID else { return [] }
        var descriptor = FetchDescriptor<AgentTask>(
            predicate: #Predicate { $0.workspace?.id == workspaceID },
            sortBy: [SortDescriptor(\AgentTask.updatedAt, order: .reverse)]
        )
        descriptor.fetchLimit = taskLimit
        return try context.fetch(descriptor)
    }

    private nonisolated static func rows(of sources: [Source], in context: ModelContext) throws -> [Row] {
        var dated: [(row: Row, date: Date)] = []
        for source in sources {
            try Task.checkCancellation()
            let files = try TaskHeaderFilesReader.facts(
                scope: source.scope, inputs: source.inputs, taskFolder: source.taskFolder,
                workspacePath: source.workspacePath, modelContext: context
            )
            dated += WorkspaceRailOutputPresentation.facts(from: files).files.prefix(rowLimit).map { file in
                (
                    Row(path: file.path),
                    files.activityDates[TaskHeaderFilesReader.Facts.pathIdentity(file.path)] ?? .distantPast
                )
            }
        }
        var seen = Set<String>()
        return Array(dated.sorted { $0.date > $1.date }.map(\.row).filter { seen.insert($0.path).inserted }.prefix(rowLimit))
    }
}
