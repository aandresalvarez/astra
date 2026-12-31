import SwiftUI
import ASTRAModels

/// Overview and Tasks: the two pages of a workspace that hold the new-task
/// composer.
///
/// Both are one `ChatPanelView` in one place of the view tree, so a change
/// between them keeps the caret and what the person wrote. Another workspace
/// gets a composer of its own: a text written for one workspace must not start
/// a task in the next. `drafts` keeps the text while no composer shows it.
struct WorkspaceComposerPage: View {
    let workspace: Workspace
    /// `.overview` or `.tasks`; see `WorkspaceSection.hasComposer`.
    let section: WorkspaceSection
    /// Owned by the window.
    let drafts: WorkspaceComposerDraftStore
    /// Owned by the window, and loaded for its header.
    let capabilityRows: WorkspaceShellCapabilityRows
    /// `SceneSelectionModel.sectionRequest`. The section alone does not tell a
    /// click on the page's own tab, and it also changes when a task opens.
    var sectionRequest = 0
    /// `SceneSelectionModel.composerFocusRequest`.
    var composerFocusRequest = 0
    let onOpenSection: (WorkspaceSection) -> Void

    // The board and the latest tasks.
    let onOpenTask: (AgentTask) -> Void
    let onDeleteTask: (AgentTask) -> Void
    var onSetDoneState: ((AgentTask, Bool) -> Void)?
    var onSetManyDone: (([AgentTask], Bool) -> [AgentTask])?

    // The composer.
    let taskQueue: TaskQueue
    var sshReloadTrigger = 0
    var isPlanCanvasVisible = false
    let onQuickRun: (AgentTask) -> Void
    let onTaskCreated: (AgentTask) -> Void
    let onAddSSHConnection: () -> Void
    let onManageSkills: () -> Void
    let onOpenPlan: (AgentTask) -> Void
    let onStartWorkspaceAppStudio: (String?) -> Void
    let onStartMCPInstallReview: (MCPInstallChatRequest) -> Void

    /// Picked once per window, as in `ChatPanelView`: a line that changes while
    /// the person reads it is worse than one that repeats.
    @State private var prompt = ChatPanelView.newTaskPrompts.randomElement() ?? "What should we get done?"
    @State private var session = WorkspaceComposerSession()

    var body: some View {
        // A deleted workspace runs this body once more before it leaves the screen.
        if workspace.isLive { page } else { Color.clear }
    }

    private var page: some View {
        let workspaceID = workspace.id
        return ChatPanelView(
            taskQueue: taskQueue,
            workspace: workspace,
            sshReloadTrigger: sshReloadTrigger,
            onQuickRun: { task in
                drafts.textWasSent(from: workspaceID)
                onQuickRun(task)
            },
            onTaskCreated: { task in
                drafts.conversationBecameTask(in: workspaceID)
                onTaskCreated(task)
            },
            onAddSSHConnection: onAddSSHConnection,
            onManageSkills: onManageSkills,
            isPlanCanvasVisible: isPlanCanvasVisible,
            onOpenPlan: onOpenPlan,
            onStartWorkspaceAppStudio: { prompt in
                drafts.textWasSent(from: workspaceID)
                onStartWorkspaceAppStudio(prompt)
            },
            onStartMCPInstallReview: onStartMCPInstallReview,
            idleLayout: idleLayout,
            composerFocusRequest: composerFocusRequest,
            onConversationChange: { session.conversationChanged(isActive: $0) },
            unsentDraft: WorkspaceComposerDraftSlot(store: drafts, workspaceID: workspaceID)
        )
        .id(session.composerIdentity(in: workspaceID))
        .background(Stanford.panelBackground)
        .onChange(of: sectionRequest) { session.pageRequested() }
        .onChange(of: workspaceID) { session.workspaceChanged() }
    }

    private var idleLayout: ChatPanelIdleLayout {
        guard section != .tasks else {
            return .page(above: AnyView(withNotice(WorkspaceTasksPageBoard(
                workspace: workspace,
                onOpenTask: onOpenTask,
                onDeleteTask: onDeleteTask,
                onSetDoneState: onSetDoneState,
                onSetManyDone: onSetManyDone
            ))))
        }
        return .page(
            above: AnyView(withNotice(WorkspaceOverviewHeading(prompt: prompt))),
            below: AnyView(WorkspaceOverviewSummary(
                workspace: workspace,
                capabilityRows: capabilityRows,
                onOpenSection: onOpenSection,
                onOpenTask: onOpenTask
            ))
        )
    }

    /// What a capability needs from the person is said right above the composer:
    /// it matters for what they are about to ask.
    private func withNotice(_ page: some View) -> some View {
        VStack(spacing: 0) {
            page
            CapabilityRepairComposerNotice(workspace: workspace)
        }
    }
}

/// When the composer keeps what it holds, and when it starts empty.
///
/// A conversation takes the page's place. It closes when the person asks for a
/// page, the other one or the one they are on, because Tasks must then show the
/// board. It is saved as a draft, as when a person leaves today's new-task
/// screen. With no conversation there is nothing to close.
struct WorkspaceComposerSession: Equatable {
    struct Identity: Hashable {
        let workspaceID: UUID
        let conversation: Int
    }

    private var conversation = 0
    private(set) var hasConversation = false

    func composerIdentity(in workspaceID: UUID) -> Identity {
        Identity(workspaceID: workspaceID, conversation: conversation)
    }

    mutating func conversationChanged(isActive: Bool) {
        hasConversation = isActive
    }

    /// The person clicked a tab, or something else asked for a page. A task
    /// that opens or closes is not a request.
    mutating func pageRequested() {
        guard hasConversation else { return }
        conversation += 1
        hasConversation = false
    }

    /// The identity already gives the other workspace a new composer.
    mutating func workspaceChanged() {
        hasConversation = false
    }
}
