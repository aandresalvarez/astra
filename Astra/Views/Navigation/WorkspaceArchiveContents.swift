import Foundation
import SwiftData
import ASTRACore
import ASTRAModels

/// What a workspace holds, for the question before it is deleted. The two lists
/// there have to be true, so every number follows what
/// `TaskLifecycleCoordinator.deleteWorkspace` deletes: the rows of the
/// workspace, and never a file of the person.
struct WorkspaceArchiveContents: Equatable {
    /// Like the board: a draft has no card there and is counted on its own.
    var tasks = 0
    var drafts = 0
    var hasInstructions = false
    var facts = 0
    var routines = 0
    var apps = 0
    var templates = 0
    var hasOwnTools = false
    var hasOwnConnections = false
    /// The Docker containers its tasks ran in.
    var containers = 0
    /// The names of its folders, the main one first.
    var folders: [String] = []
}

@MainActor
extension WorkspaceArchiveContents {
    init(of workspace: Workspace, in modelContext: ModelContext) {
        let live = workspace.tasks.filter(\.isLive)
        drafts = live.filter { TaskHygiene.isHiddenFromBoard($0) }.count
        // The answer of a merged run is in the task that grows, which counts.
        tasks = WorkspaceTasksPageContent.boardTasks(live).count
        hasInstructions = !workspace.instructions.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        facts = workspace.memories.count
        routines = workspace.schedules.filter(\.isLive).count
        templates = workspace.templates.filter(\.isLive).count
        hasOwnTools = !workspace.skills.isEmpty || !workspace.localTools.isEmpty
        hasOwnConnections = !workspace.connectors.isEmpty
        containers = WorkspaceContainerCleanup.containerNames(of: live).count
        folders = WorkspacePathPresentation.descriptors(
            primaryPath: workspace.primaryPath, additionalPaths: workspace.additionalPaths
        ).map(\.title)
        let id = workspace.id
        apps = (try? modelContext.fetchCount(
            FetchDescriptor<WorkspaceApp>(predicate: #Predicate { $0.workspaceID == id })
        )) ?? 0
    }
}
