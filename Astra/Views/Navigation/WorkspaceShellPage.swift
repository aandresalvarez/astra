import SwiftUI
import ASTRAModels

/// Which view shows a page. Overview and Tasks are one: both hold the composer,
/// and a change between them must keep what the person wrote.
enum WorkspaceShellPageKind: Equatable {
    case composer
    case context
    case list

    init(_ section: WorkspaceSection) {
        switch section {
        case .overview, .tasks: self = .composer
        case .context: self = .context
        case .apps, .folders, .capabilities, .routines: self = .list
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

    var body: some View {
        switch WorkspaceShellPageKind(pages.section) {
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
                onAddSSHConnection: onAddSSHConnection,
                sshReloadTrigger: sshReloadTrigger,
                capabilityRows: pages.capabilityRows
            )
        }
    }
}
