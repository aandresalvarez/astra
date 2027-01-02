import SwiftUI
import ASTRAModels

/// Overview and Tasks of an archived workspace. No task starts there, so there
/// is no composer, and each page is only what stood around it.
///
/// It is a view of its own, and not a composer that hides: the text a person
/// did not send stays in `WorkspaceComposerDraftStore` and is there again after
/// the restore.
struct WorkspaceArchivedHome: View {
    let workspace: Workspace
    /// `.overview` or `.tasks`.
    let section: WorkspaceSection
    let capabilityRows: WorkspaceShellCapabilityRows
    let onOpenSection: (WorkspaceSection) -> Void
    let onOpenTask: (AgentTask) -> Void

    var body: some View {
        page
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Stanford.workspaceContent)
            // The queries of a page are for one workspace.
            .id(workspace.persistentModelID)
    }

    @ViewBuilder
    private var page: some View {
        if section == .tasks {
            // The board of an archived workspace offers neither of the rest.
            WorkspaceTasksPageBoard(
                workspace: workspace, onOpenTask: onOpenTask, onDeleteTasks: { _ in }, onSetDoneState: nil
            )
        } else {
            WorkspaceOverviewSummary(
                workspace: workspace,
                capabilityRows: capabilityRows,
                onOpenSection: onOpenSection,
                onOpenTask: onOpenTask
            )
        }
    }
}

/// A draft in an archived workspace: what was written so far, to read and to
/// copy. In use it is the composer that shows it.
struct WorkspaceArchivedDraft: View {
    let task: AgentTask

    var body: some View {
        if task.isLive {
            VStack(spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 20) {
                        Text(WorkspaceArchiveWords.draftDetail)
                            .font(Stanford.ui(14))
                            .foregroundStyle(Stanford.textSecondary)
                        ForEach(WorkspaceArchivedDraftLine.lines(of: task)) { line in
                            if line.isFromPerson {
                                ChatTranscriptUserBubble(
                                    attributedText: AttributedString(line.text), style: .workspace, copyText: line.text
                                )
                            } else {
                                MarkdownTextView(text: line.text, maxContentWidth: Stanford.chatParagraphMaxWidth)
                                    .equatable()
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .textSelection(.enabled)
                            }
                        }
                    }
                    .frame(maxWidth: WorkspacePageLayout.columnWidth, alignment: .leading)
                    .padding(.horizontal, WorkspacePageLayout.horizontalPadding)
                    .padding(.vertical, WorkspacePageLayout.verticalPadding)
                    .frame(maxWidth: .infinity)
                }
                WorkspaceArchivedTaskFooter(task: task)
            }
            .background(Stanford.workspaceContent)
        } else {
            Color.clear
        }
    }
}

/// One message of a draft.
struct WorkspaceArchivedDraftLine: Identifiable, Equatable {
    let id: Int
    let isFromPerson: Bool
    let text: String

    /// The conversation as the composer saved it. A draft that never was one,
    /// such as a queued task that went back, has its messages in its history or
    /// only what it should do.
    @MainActor
    static func lines(of task: AgentTask) -> [WorkspaceArchivedDraftLine] {
        let saved = (try? JSONDecoder().decode(
            [DraftChatMessagePayload].self, from: Data(task.draftMessages.utf8)
        )) ?? []
        var messages = saved.map { ($0.role == "user", $0.content) }
        if messages.isEmpty {
            let fromPerson = TaskEventTypes.Conversation.userMessage.rawValue
            messages = TaskHistoryRead.records(for: task, ofTypes: [fromPerson, "agent.response"])
                .map { ($0.type == fromPerson, $0.payload) }
        }
        if messages.isEmpty { messages = [(true, task.goal)] }
        return messages
            .filter { !$0.1.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .enumerated()
            .map { WorkspaceArchivedDraftLine(id: $0.offset, isFromPerson: $0.element.0, text: $0.element.1) }
    }
}
