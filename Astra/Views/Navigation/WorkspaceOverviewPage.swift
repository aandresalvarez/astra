import SwiftData
import SwiftUI
import ASTRACore
import ASTRAModels

/// Reads what the Overview shows under the composer, and all it shows in an
/// archived workspace, which has none.
///
/// It owns its queries, and not the page around it: a running task saves many
/// times a minute, and each save must not run the composer's body again.
struct WorkspaceOverviewSummary: View {
    let workspace: Workspace
    /// The header of the window loads them.
    let capabilityRows: WorkspaceShellCapabilityRows
    let onOpenSection: (WorkspaceSection) -> Void
    let onOpenTask: (AgentTask) -> Void

    @Environment(\.capabilityAttention) private var attention
    @Environment(\.isWorkspaceArchived) private var isArchived
    @Environment(\.modelContext) private var modelContext
    @Query private var tasks: [AgentTask]
    @Query private var apps: [WorkspaceApp]
    @State private var newTaskFolder: WorkspaceNewTaskFolder?

    init(
        workspace: Workspace,
        capabilityRows: WorkspaceShellCapabilityRows,
        onOpenSection: @escaping (WorkspaceSection) -> Void,
        onOpenTask: @escaping (AgentTask) -> Void
    ) {
        self.workspace = workspace
        self.capabilityRows = capabilityRows
        self.onOpenSection = onOpenSection
        self.onOpenTask = onOpenTask
        _tasks = WorkspacePageQueries.tasks(of: workspace)
        _apps = WorkspacePageQueries.apps(of: workspace)
    }

    var body: some View {
        // A deleted workspace runs this body once more before it leaves the screen.
        if workspace.isLive {
            let choice = WorkspaceNewTaskFolder.Choice(of: workspace)
            WorkspaceOverviewBody(
                cards: isArchived ? WorkspaceOverviewCards.forReading(cards) : cards,
                latest: WorkspaceOverviewLatestTasks(
                    tasks: tasks, stops: attention?.stops.byTask ?? [:],
                    waits: TaskPages.shared.waitingTasks, isArchived: isArchived
                ),
                onOpenSection: onOpenSection,
                onOpenTask: { id in
                    if let task = tasks.first(where: { $0.id == id }) { onOpenTask(task) }
                },
                onUseMainFolder: {
                    WorkspaceNewTaskFolder.useMainFolder(of: workspace, modelContext: modelContext)
                }
            )
            .task(id: choice) {
                let folder = await WorkspaceNewTaskFolder.read(choice)
                if !Task.isCancelled { newTaskFolder = folder }
            }
        } else {
            Color.clear
        }
    }

    private var cards: [WorkspaceOverviewCard] {
        WorkspaceOverviewCards.cards(
            instructions: workspace.instructions,
            memoryCount: workspace.memories.count,
            capabilities: capabilityRows[workspace].map {
                WorkspaceOverviewCapabilities(
                    names: $0.map(\.name),
                    unlistedCount: WorkspaceHomeCapabilityRow.unlistedEnabledCount(in: workspace, rows: $0)
                )
            },
            folders: WorkspacePathPresentation.descriptors(
                primaryPath: workspace.primaryPath,
                additionalPaths: workspace.additionalPaths
            ).map(\.title),
            newTaskFolder: newTaskFolder?.path == workspace.activeWorkingPath ? newTaskFolder : nil,
            apps: apps.map(\.name)
        )
    }
}

enum WorkspacePageQueries {
    /// Unsorted: `KanbanCategory.sortedTasks` and "Latest tasks" order the rows
    /// themselves, and an `ORDER BY` would sort the whole result twice.
    static func tasks(of workspace: Workspace) -> Query<AgentTask, [AgentTask]> {
        let workspaceID = workspace.id
        return Query(filter: #Predicate<AgentTask> { $0.workspace?.id == workspaceID })
    }

    static func apps(of workspace: Workspace) -> Query<WorkspaceApp, [WorkspaceApp]> {
        let workspaceID = workspace.id
        return Query(filter: #Predicate<WorkspaceApp> { $0.workspaceID == workspaceID }, sort: \WorkspaceApp.name)
    }
}
