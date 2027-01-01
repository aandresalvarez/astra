import SwiftUI
import ASTRAModels

/// Which view shows a page. Overview and Tasks are one: both hold the composer,
/// and a change between them must keep what the person wrote.
enum WorkspaceShellPageKind: Equatable {
    case composer
    case files
    case context
    case list

    init(_ section: WorkspaceSection) {
        switch section {
        case .overview, .tasks: self = .composer
        case .files: self = .files
        case .context: self = .context
        case .apps, .capabilities, .routines: self = .list
        }
    }
}

/// What the window owns for its workspace pages. Nil in a window without
/// workspace navigation, which shows today's workspace home.
@MainActor
struct WorkspaceShellPages {
    let section: WorkspaceSection
    let startsWithCursor: Bool
    let sectionRequest: Int
    let composerFocusRequest: Int
    let composerDrafts: WorkspaceComposerDraftStore
    let contextDrafts: WorkspaceContextDraftStore
    let capabilityRows: WorkspaceShellCapabilityRows
    let capabilities: WorkspaceCapabilityRoutes
    /// The row of the Capabilities page to unfold: a connection's ID, or the ID
    /// of a package.
    let openedCapability: String?
    let files: WorkspaceFilesStore
    let documents: ShelfMarkdownSession
    let onOpenGeneratedFile: (String) -> Void
    let onOpenSectionFromOverview: (WorkspaceSection) -> Void
}

/// The selected page of a workspace.
struct WorkspaceShellPage: View {
    let pages: WorkspaceShellPages
    let workspace: Workspace
    let taskQueue: TaskQueue
    let sshReloadTrigger: Int
    let isPlanCanvasVisible: Bool
    let onOpenTask: (AgentTask) -> Void
    let onDeleteTask: (AgentTask) -> Void
    let onSetDoneState: (AgentTask, Bool) -> Void
    let onSetManyDone: ([AgentTask], Bool) -> [AgentTask]
    let onQuickRun: (AgentTask) -> Void
    let onTaskCreated: (AgentTask) -> Void
    let onAddSSHConnection: () -> Void
    let onManageSkills: () -> Void
    let onOpenPlan: (AgentTask) -> Void
    let onStartWorkspaceAppStudio: (String?) -> Void
    let onStartMCPInstallReview: (MCPInstallChatRequest) -> Void
    let onConfigure: () -> Void
    let onManageCapabilities: () -> Void
    let onOpenWorkspaceApp: ((WorkspaceApp) -> Void)?
    let onNewSchedule: () -> Void
    let onEditSchedule: (TaskSchedule) -> Void
    @Environment(\.isWorkspaceArchived) private var isArchived

    var body: some View {
        switch WorkspaceShellPageKind(pages.section) {
        case .composer where isArchived:
            WorkspaceArchivedHome(
                workspace: workspace,
                section: pages.section,
                capabilityRows: pages.capabilityRows,
                onOpenSection: pages.onOpenSectionFromOverview,
                onOpenTask: onOpenTask
            )
        case .composer:
            WorkspaceComposerPage(
                workspace: workspace,
                section: pages.section,
                drafts: pages.composerDrafts,
                capabilityRows: pages.capabilityRows,
                sectionRequest: pages.sectionRequest,
                composerFocusRequest: pages.composerFocusRequest,
                onOpenSection: pages.onOpenSectionFromOverview,
                onOpenTask: onOpenTask,
                onDeleteTask: onDeleteTask,
                onSetDoneState: onSetDoneState,
                onSetManyDone: onSetManyDone,
                taskQueue: taskQueue,
                sshReloadTrigger: sshReloadTrigger,
                isPlanCanvasVisible: isPlanCanvasVisible,
                onQuickRun: onQuickRun,
                onTaskCreated: onTaskCreated,
                onAddSSHConnection: onAddSSHConnection,
                onManageSkills: onManageSkills,
                onOpenPlan: onOpenPlan,
                onStartWorkspaceAppStudio: onStartWorkspaceAppStudio,
                onStartMCPInstallReview: onStartMCPInstallReview
            )
        case .files:
            WorkspaceFilesPage(
                workspace: workspace,
                session: pages.documents,
                files: pages.files,
                serversReloadTrigger: sshReloadTrigger,
                onAddServer: onAddSSHConnection,
                onOpenGeneratedFile: pages.onOpenGeneratedFile
            )
        case .context:
            WorkspaceContextPage(
                workspace: workspace, drafts: pages.contextDrafts, startsWithCursor: pages.startsWithCursor
            )
        case .list:
            WorkspaceSectionPage(
                section: pages.section,
                workspace: workspace,
                onNewApp: { onStartWorkspaceAppStudio(nil) },
                onConfigure: onConfigure,
                onManageCapabilities: onManageCapabilities,
                onOpenWorkspaceApp: onOpenWorkspaceApp,
                onNewSchedule: onNewSchedule,
                onEditSchedule: onEditSchedule,
                capabilityRows: pages.capabilityRows,
                capabilityRoutes: pages.capabilities,
                openedCapability: pages.openedCapability
            )
        }
    }
}
