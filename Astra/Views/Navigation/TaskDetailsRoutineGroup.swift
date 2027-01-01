import SwiftUI
import ASTRAModels
import ASTRAPersistence

/// The routine that starts the open task, or the way to make one. An archived
/// workspace gets no new routine, so there it is only the first.
struct TaskDetailsRoutineGroup: View {
    let task: AgentTask
    let workspace: Workspace
    let relay: TaskDetailsRelay

    @State private var draft: TaskDetailsRoutineDraft?
    @Environment(\.isWorkspaceArchived) private var isArchived

    var body: some View {
        if task.isLive, workspace.isLive {
            let routine = TaskDetailsRoutine(task: task, schedules: workspace.schedules)
            if routine != nil || !isArchived { group(routine) }
        }
    }

    private func group(_ routine: TaskDetailsRoutine?) -> some View {
        TaskDetailsGroup(title: "Routine") {
            TaskDetailsRoutineRow(name: routine?.schedule.name, detail: routine?.detail, help: routine?.help) {
                if let routine {
                    relay.actions.openRoutine(routine.schedule)
                } else if let repeatTask = relay.actions.repeatTask {
                    repeatTask()
                } else {
                    beginRoutine()
                }
            }
        }
        .sheet(item: $draft) { draft in
            ScheduleEditorView(
                workspace: workspace,
                prefillName: draft.name,
                prefillGoal: draft.goal,
                prefillRuntimeID: draft.runtimeID,
                prefillModel: draft.model,
                prefillBudget: draft.tokenBudget,
                prefillSkillIDs: draft.skillIDs,
                prefillConversationContext: draft.conversationContext,
                prefillSourceTaskID: draft.id
            )
        }
    }

    private func beginRoutine() {
        let task = task
        let taskID = task.id
        let workspacePath = TaskWorkspaceAccess(task: task).effectiveWorkspacePath
        Task {
            let transcript = await TaskDetailsRoutineDraft.transcript(taskID: taskID, workspacePath: workspacePath)
            guard task.isLive else { return }
            draft = TaskDetailsRoutineDraft(task: task, transcript: transcript)
        }
    }
}

/// What a new routine takes from the task, as "Convert to Routine" does.
struct TaskDetailsRoutineDraft: Identifiable, Equatable {
    /// The task it comes from.
    let id: UUID
    let name: String
    let goal: String
    let runtimeID: String
    let model: String
    let tokenBudget: Int
    let skillIDs: Set<String>
    let conversationContext: String

    @MainActor
    init(task: AgentTask, transcript: String?) {
        id = task.id
        name = task.title
        goal = task.goal
        runtimeID = task.resolvedRuntimeID.rawValue
        model = task.model
        tokenBudget = task.tokenBudget
        skillIDs = Set(task.skills.map { $0.id.uuidString })
        conversationContext = (["Current task goal:\n\(task.goal)"]
            + (transcript.map { ["Recent task conversation transcript:\n\($0)"] } ?? []))
            .joined(separator: "\n\n")
    }

    /// Reads the answers of the task from its folder.
    static func transcript(taskID: UUID, workspacePath: String) async -> String? {
        await Task.detached(priority: .userInitiated) {
            PromptContextIOSnapshotLoader.snapshot(taskFolder: WorkspaceFileLayout.readableTaskFolder(
                workspacePath: workspacePath, taskID: taskID
            )).recentConversationTranscript?.text
        }.value
    }
}

struct TaskDetailsRoutineRow: View {
    /// Nil when no routine is behind the task.
    let name: String?
    let detail: String?
    let help: String?
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            if let name {
                routine(name)
            } else {
                TaskDetailsVerbRow(symbolName: "repeat", title: "Repeat this task…")
            }
        }
        .buttonStyle(TaskDetailsRowButtonStyle())
        .help(help ?? "Run this task again on the days that you choose")
    }

    private func routine(_ name: String) -> some View {
        HStack(spacing: TaskDetailsLayout.iconSpacing) {
            Image(systemName: "repeat")
                .foregroundStyle(.secondary)
                .frame(width: TaskDetailsLayout.iconWidth)
            VStack(alignment: .leading, spacing: 1) {
                Text(name).lineLimit(1)
                if let detail {
                    Text(detail)
                        .font(Stanford.ui(12))
                        .foregroundStyle(Stanford.textSecondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 4)
            Image(systemName: "chevron.right")
                .font(Stanford.ui(9, weight: .semibold))
                .foregroundStyle(Stanford.textTertiary)
        }
        .font(Stanford.ui(13))
        .frame(maxWidth: .infinity, minHeight: 38, alignment: .leading)
        .contentShape(Rectangle())
    }
}
