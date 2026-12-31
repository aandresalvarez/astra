import SwiftUI
import ASTRAModels

private struct RepeatOpenTaskKey: EnvironmentKey {
    static let defaultValue: (() -> Void)? = nil
}

extension EnvironmentValues {
    /// Shows a new routine that starts from the open task. The window builds it
    /// again with each of its updates, so only small views read it.
    var repeatOpenTask: (() -> Void)? {
        get { self[RepeatOpenTaskKey.self] }
        set { self[RepeatOpenTaskKey.self] = newValue }
    }
}

/// What the menu of a task and "/routine" open: the page of a new routine, or
/// the editor in the window without workspace navigation.
struct TaskRoutineEditor: ViewModifier {
    let task: AgentTask
    @Binding var isPresented: Bool
    let conversation: () -> String
    @Environment(\.repeatOpenTask) private var repeatOpenTask

    func body(content: Content) -> some View {
        content
            .onChange(of: isPresented) {
                guard isPresented, let repeatOpenTask else { return }
                isPresented = false
                repeatOpenTask()
            }
            .sheet(isPresented: repeatOpenTask == nil ? $isPresented : .constant(false)) {
                if task.isLive, let workspace = task.workspace {
                    ScheduleEditorView(
                        workspace: workspace,
                        prefillName: task.title,
                        prefillGoal: task.goal,
                        prefillRuntimeID: task.resolvedRuntimeID.rawValue,
                        prefillModel: task.model,
                        prefillBudget: task.tokenBudget,
                        prefillSkillIDs: Set(task.skills.map { $0.id.uuidString }),
                        prefillConversationContext: conversation(),
                        prefillSourceTaskID: task.id
                    )
                }
            }
    }
}
