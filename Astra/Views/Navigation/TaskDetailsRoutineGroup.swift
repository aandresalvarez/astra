import SwiftUI
import ASTRAModels
import ASTRAPersistence

/// The routine that starts the open task, or the way to make one. An archived
/// workspace gets no new routine, so there it is only the first.
struct TaskDetailsRoutineGroup: View {
    let task: AgentTask
    let workspace: Workspace
    let relay: TaskDetailsRelay

    @Environment(\.isWorkspaceArchived) private var isArchived

    var body: some View {
        if task.isLive, workspace.isLive {
            let routine = TaskDetailsRoutine(task: task, schedules: workspace.schedules)
            if routine != nil || (!isArchived && relay.actions.repeatTask != nil) { group(routine) }
        }
    }

    private func group(_ routine: TaskDetailsRoutine?) -> some View {
        TaskDetailsGroup(title: "Routine") {
            TaskDetailsRoutineRow(name: routine?.schedule.name, detail: routine?.detail, help: routine?.help) {
                if let routine {
                    relay.actions.openRoutine(routine.schedule)
                } else {
                    relay.actions.repeatTask?()
                }
            }
        }
    }
}

/// What a new routine takes from the task.
struct TaskDetailsRoutineDraft: Identifiable, Equatable {
    /// The task it comes from.
    let id: UUID
    let name: String
    let goal: String
    let conversationContext: String
    let agent: RoutineAgent
    let tokenBudget: Int
    let skillIDs: [String]

    var source: RoutineSource {
        RoutineSource(
            taskID: id, title: name, conversation: conversationContext,
            agent: agent, tokenBudget: tokenBudget, skillIDs: skillIDs
        )
    }

    @MainActor
    init(task: AgentTask, transcript: String?) {
        id = task.id
        name = task.title
        goal = task.goal
        conversationContext = (["Current task goal:\n\(task.goal)"]
            + (transcript.map { ["Recent task conversation transcript:\n\($0)"] } ?? []))
            .joined(separator: "\n\n")
        let model = task.model.trimmingCharacters(in: .whitespacesAndNewlines)
        agent = model.isEmpty ? .asInNewTasks : .fixed(task.resolvedRuntimeID, model: model)
        tokenBudget = task.tokenBudget
        skillIDs = task.skills.filter(\.isLive).map(\.id.uuidString)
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
                .foregroundStyle(Stanford.textSecondary)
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
