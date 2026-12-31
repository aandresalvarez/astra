import AppKit
import SwiftData
import SwiftUI
import ASTRAModels
import ASTRAPersistence

/// The header row with its data. It holds the queries the row needs, so a change
/// runs this body and not the one of the window.
///
/// It has no query for tasks, and none for a type with a relationship to them.
/// `AgentEventRecorder` writes `updatedAt` for each piece of a streamed answer,
/// and each write runs the body of a view with such a query again. The number
/// on the tab comes from `activityModel`, which counts outside the view update.
///
/// The scene builds it again for each key typed in the open task, because that
/// task sends its controls again. It is therefore compared by `Inputs`: what
/// changes with a key arrives through the environment (`WorkspaceShellSlots`),
/// where only the slots read it.
struct WorkspaceShellHeader: View, Equatable {
    /// What the window decides. The rest comes from the store.
    struct Inputs: Equatable {
        var workspaceID: PersistentIdentifier
        var section: WorkspaceSection
        var openTaskID: PersistentIdentifier?
        var isDetailsShown = false
    }

    let inputs: Inputs
    let workspace: Workspace
    let openTask: AgentTask?
    /// The one of the window. The feed in the bar keeps it up to date.
    let activityModel: WorkspaceBarActivityModel
    /// Filled here for the number on the tab, and read by Overview and the
    /// Capabilities page.
    let capabilityRows: WorkspaceShellCapabilityRows
    let contextDrafts: WorkspaceContextDraftStore
    let actions: WorkspaceShellHeaderActions

    // Both types keep plain IDs of their workspace and task.
    @Query private var apps: [WorkspaceApp]
    @Query private var turnRequests: [TaskTurnRequest]
    @Environment(\.modelContext) private var modelContext
    @Environment(\.capabilityAttention) private var attention

    init(
        workspace: Workspace,
        section: WorkspaceSection,
        openTask: AgentTask?,
        isDetailsShown: Bool,
        activityModel: WorkspaceBarActivityModel,
        capabilityRows: WorkspaceShellCapabilityRows,
        contextDrafts: WorkspaceContextDraftStore,
        actions: WorkspaceShellHeaderActions
    ) {
        inputs = Inputs(
            workspaceID: workspace.persistentModelID,
            section: section,
            openTaskID: openTask?.persistentModelID,
            isDetailsShown: isDetailsShown
        )
        self.workspace = workspace
        self.openTask = openTask
        self.activityModel = activityModel
        self.capabilityRows = capabilityRows
        self.contextDrafts = contextDrafts
        self.actions = actions
        _apps = WorkspacePageQueries.apps(of: workspace)
        _turnRequests = WorkspaceBarActivityFeed.liveRequests()
    }

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.inputs == rhs.inputs }

    var body: some View {
        // A deleted workspace runs this body once more before it leaves the screen.
        if workspace.isLive {
            row
                .background {
                    if needsCapabilityLoader {
                        WorkspaceShellCapabilityLoader(workspace: workspace, rows: capabilityRows).equatable()
                    }
                }
                // Nothing waits for a capability of an archived workspace, so
                // nobody has to look at them.
                .background { if !workspace.isArchived { CapabilityAttentionFeed(workspace: workspace) } }
        } else {
            WorkspaceShellEmptyHeader(openTask: nil)
        }
    }

    /// The loader queries types with a relationship to tasks, so it runs for
    /// each write of a task. With a task open it is there only while the rows
    /// are missing or old.
    private var needsCapabilityLoader: Bool {
        openTask == nil || !capabilityRows.isCurrent(for: workspace)
    }

    private var row: some View {
        let task = openTask?.isLive == true ? openTask : nil
        let activity = task.flatMap { activityModel.activity(of: $0, requests: turnRequests) }
        return WorkspaceHeaderRow(
            model: model(task: task, activity: activity),
            actions: rowActions(task: task),
            taskMenu: { renameTask in
                WorkspaceShellTaskControlsSlot()
                    .environment(\.workspaceShellTaskMenu, workspace.isArchived ? nil : task.map {
                        actions.taskMenu(
                            for: $0, activity: activity, rename: renameTask,
                            togglePinned: { TaskPinning.toggle($0, in: modelContext) }
                        )
                    })
            },
            trailing: { WorkspaceShellTrailingSlot() }
        )
    }

    private func model(task: AgentTask?, activity: TaskActivityPresentation?) -> WorkspaceHeaderModel {
        var model = WorkspaceHeaderModel(workspaceID: workspace.id, workspaceName: workspace.name)
        model.chosenTile = WorkspaceTileLook(workspace)
        model.isStarred = workspace.isStarred
        model.isArchived = workspace.isArchived
        model.sections = WorkspaceSection.visible(hasApps: !apps.isEmpty, selected: inputs.section)
        model.selectedSection = inputs.section
        model.counts = WorkspaceSectionCounts(
            workspace: workspace, apps: apps.count, capabilityRows: capabilityRows[workspace]
        ).bySection
        model.counts[.tasks] = activityModel.taskCount(in: workspace.id)
        if contextDrafts.hasUnsavedChanges(in: workspace.id) { model.editedSections = [.context] }
        if attention?.problems(in: workspace).isEmpty == false { model.brokenSections = [.capabilities] }
        model.openTask = task.map { WorkspaceHeaderTask(task: $0, activity: activity, stop: attention?.stops[$0]) }
        if workspace.isArchived, let state = model.openTask?.state { model.openTask?.state = state.asRecord }
        model.isDetailsShown = inputs.isDetailsShown
        return model
    }

    /// What opens something is there for every workspace, and the rest only for
    /// one in use.
    private func rowActions(task: AgentTask?) -> WorkspaceHeaderActions {
        var row = WorkspaceHeaderActions(openSection: actions.openSection, newTask: actions.newTask)
        if let url = WorkspaceFinderDestination.url(for: workspace.primaryPath) {
            row.openWorkspaceFolder = { NSWorkspace.shared.open(url) }
        }
        row.taskPickerEntries = { activityModel.pickerEntries(in: workspace, requests: turnRequests) }
        row.openTask = { id in
            if let task = activityModel.task(id) { actions.openTask(task) }
        }
        if task != nil { row.toggleDetails = actions.toggleDetails }
        guard !workspace.isArchived else {
            row.restoreWorkspace = { actions.restoreWorkspace(workspace) }
            row.deleteWorkspaceForever = { actions.deleteWorkspaceForever(workspace) }
            return row
        }
        if apps.isEmpty, inputs.section != .apps { row.openApps = { actions.openSection(.apps) } }
        row.renameWorkspace = { actions.renameWorkspace(workspace) }
        row.editWorkspaceDetails = { actions.editWorkspace(workspace) }
        row.toggleWorkspaceStar = toggleStar
        row.archiveWorkspace = { actions.archiveWorkspace(workspace) }
        guard let task else { return row }
        row.toggleTaskDone = { actions.toggleTaskDone(task) }
        row.renameTask = { rename(task, to: $0) }
        return row
    }

    private func toggleStar() {
        workspace.isStarred.toggle()
        workspace.updatedAt = Date()
        WorkspacePersistenceCoordinator.saveAndAutoExport(workspace: workspace, modelContext: modelContext)
    }

    private func rename(_ task: AgentTask, to title: String) {
        task.title = title
        task.updatedAt = Date()
        WorkspacePersistenceCoordinator.saveAndAutoExport(workspace: task.workspace, modelContext: modelContext)
    }
}

/// What the header asks the window to do.
@MainActor
struct WorkspaceShellHeaderActions {
    var openSection: (WorkspaceSection) -> Void
    var newTask: () -> Void
    var renameWorkspace: (Workspace) -> Void
    var editWorkspace: (Workspace) -> Void
    var archiveWorkspace: (Workspace) -> Void
    var restoreWorkspace: (Workspace) -> Void
    var deleteWorkspaceForever: (Workspace) -> Void
    var openTask: (AgentTask) -> Void
    var toggleTaskDone: (AgentTask) -> Void
    var toggleDetails: () -> Void
    var runTask: (AgentTask) -> Void
    var cancelTask: (AgentTask) -> Void
    /// Withdraws one message that waits. The task and its run go on.
    var cancelQueuedMessage: (AgentTask, UUID) -> Void
    var retryTask: (AgentTask) -> Void
    var deleteTask: (AgentTask) -> Void
}

/// The row without a workspace: it keeps its height, moves the window and holds
/// the buttons at its end. A task that belongs to no workspace has its name
/// here, and its controls.
struct WorkspaceShellEmptyHeader: View, Equatable {
    let openTask: AgentTask?

    var body: some View {
        HStack(spacing: 4) {
            if let openTask, openTask.isLive {
                Text(openTask.title)
                    .font(Stanford.heading(17))
                    .foregroundStyle(Stanford.black)
                    .lineLimit(1)
                    .allowsHitTesting(false)
                Spacer(minLength: 8)
                WorkspaceShellTaskControlsSlot()
            } else {
                Spacer(minLength: 0)
            }
            WorkspaceShellTrailingSlot()
        }
        .padding(.leading, 16)
        .padding(.trailing, 14)
        .frame(height: WorkspacePageLayout.headerHeight)
        .background { WorkspaceShellDragArea() }
        .background(Stanford.cardBackground, ignoresSafeAreaEdges: .top)
        .overlay(alignment: .bottom) {
            Rectangle().fill(Stanford.separator).frame(height: 1)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Workspace header")
    }
}
