import SwiftData
import SwiftUI
import ASTRAModels
import ASTRAPersistence

/// The routines of a workspace as pages of its section. In the window without
/// workspace navigation `ScheduleEditorView` has their place.
extension ContentView {
    var routinePageActions: RoutinePageActions {
        RoutinePageActions(
            openTask: openExistingTask,
            task: { workspaceActivity.task($0) },
            openCapabilities: { openCapabilitiesPage?() }
        )
    }

    /// From a task or another page.
    func openRoutine(_ routine: TaskSchedule) {
        guard routine.isLive, let workspace = routine.workspace ?? effectiveWorkspace, workspace.isLive else { return }
        openWorkspaceSection(.routines, in: workspace)
        routinePages.showRoutine(routine.id, in: workspace.id)
    }

    func openNewRoutine() {
        guard let workspace = effectiveWorkspace, workspace.isInUse else { return }
        openWorkspaceSection(.routines, in: workspace)
        routinePages.showNew(in: workspace.id)
    }

    /// "Repeat this task…" of the open task. Nil in the window without
    /// workspace navigation.
    var repeatOpenTask: (() -> Void)? {
        guard usesWorkspaceShell else { return nil }
        return {
            guard let task = selectedTask, task.isLive else { return }
            repeatTask(task)
        }
    }

    /// The answers of the task are read from its folder first. When the person
    /// went elsewhere in the meantime, they stay there.
    private func repeatTask(_ task: AgentTask) {
        guard let workspace = task.workspace, workspace.isInUse else { return }
        let taskID = task.id
        let path = TaskWorkspaceAccess(task: task).effectiveWorkspacePath
        Task {
            let transcript = await TaskDetailsRoutineDraft.transcript(taskID: taskID, workspacePath: path)
            guard task.isLive, workspace.isInUse, selectedTask === task else { return }
            let draft = TaskDetailsRoutineDraft(task: task, transcript: transcript)
            openWorkspaceSection(.routines, in: workspace)
            routinePages.showNew(
                repeating: RoutineSource(taskID: taskID, title: draft.name, conversation: draft.conversationContext),
                request: draft.goal, in: workspace.id
            )
        }
    }

    /// "Run now" in the header. The page shows the run, and what is in the way.
    func runRoutine(_ id: UUID) {
        guard let workspace = effectiveWorkspace, workspace.isInUse,
              let routine = workspace.schedules.first(where: { $0.isLive && $0.id == id }) else { return }
        let result = runtime.taskScheduler.runNow(routine, modelContext: modelContext, taskQueue: runtime.taskQueue)
        if case .refused(let reason) = result {
            routinePages.fail(RoutinePageText.notStarted(reason), in: workspace.id)
        }
    }
}
