import SwiftUI
import ASTRAModels

/// Under the header row on every page of an archived workspace, and over an
/// open task: what this place is, and the two ways on. It has a height of its
/// own and pushes the page down.
struct WorkspaceArchiveBand: View {
    let restore: () -> Void
    let askToDelete: () -> Void

    static let minimumHeight: CGFloat = 48

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: WorkspaceArchiveWords.archiveSymbol)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(Stanford.textSecondary)
                .frame(width: 20)
                .accessibilityHidden(true)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) { words }.fixedSize()
                VStack(alignment: .leading, spacing: 1) { words }
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.vertical, 6)
            .accessibilityElement(children: .combine)
            Spacer(minLength: 8)
            CapabilityQuietButton(WorkspaceArchiveWords.askToDeleteForever, action: askToDelete)
            CapabilityPrimaryButton(WorkspaceArchiveWords.restore, action: restore)
        }
        .padding(.leading, 24)
        .padding(.trailing, 14)
        .frame(maxWidth: .infinity, minHeight: Self.minimumHeight)
        .background(Color.primary.opacity(Stanford.fillSoft))
        .overlay(alignment: .bottom) { Divider() }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("WorkspaceArchiveBand")
    }

    @ViewBuilder
    private var words: some View {
        Text(WorkspaceArchiveWords.bandTitle)
            .font(Stanford.ui(14, weight: .semibold))
            .foregroundStyle(Stanford.black)
        Text(WorkspaceArchiveWords.bandDetail)
            .font(Stanford.ui(14))
            .foregroundStyle(Stanford.textSecondary)
    }
}

/// The band while the workspace of the window is archived, and nothing else
/// before that. A view of its own reads the workspace, so that archiving does
/// not run the window.
struct WorkspaceArchiveBandSlot: View {
    let workspace: Workspace?
    let restore: (Workspace) -> Void
    let askToDelete: (Workspace) -> Void
    @Environment(\.isWorkspaceArchived) private var isArchived

    var body: some View {
        if isArchived, let workspace, workspace.isLive {
            WorkspaceArchiveBand(
                restore: { restore(workspace) },
                askToDelete: { askToDelete(workspace) }
            )
            .keepsRoomForSidePanels()
        }
    }
}

/// In place of the composer of a task, and of everything there that waits for
/// an answer.
struct WorkspaceArchivedTaskLine: View {
    let workspaceName: String
    let restore: () -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(WorkspaceArchiveWords.restoreToContinue(workspaceName))
                .font(Stanford.ui(14))
                .foregroundStyle(Stanford.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            WorkspacePageVerb(WorkspaceArchiveWords.restore, action: restore)
                .fixedSize()
        }
        .padding(.horizontal, 16)
        .frame(maxWidth: .infinity, minHeight: WorkspaceArchiveBand.minimumHeight)
    }
}

/// The line at the foot of an open conversation, under its column.
struct WorkspaceArchivedTaskFooter: View {
    let task: AgentTask
    @Environment(\.restoreWorkspaceKeepingTask) private var restore
    @Environment(\.taskChatUnobscuredWidth) private var unobscuredWidth

    var body: some View {
        if task.isLive {
            WorkspaceArchivedTaskLine(workspaceName: task.workspace?.name ?? "") { restore?(task) }
                .taskChatContainerFrame(unobscuredWidth: unobscuredWidth)
        }
    }
}

private struct RestoreWorkspaceKeepingTaskKey: EnvironmentKey {
    static var defaultValue: ((AgentTask) -> Void)? { nil }
}

extension EnvironmentValues {
    /// Restores the workspace of an open task, which stays open.
    var restoreWorkspaceKeepingTask: ((AgentTask) -> Void)? {
        get { self[RestoreWorkspaceKeepingTaskKey.self] }
        set { self[RestoreWorkspaceKeepingTaskKey.self] = newValue }
    }
}
