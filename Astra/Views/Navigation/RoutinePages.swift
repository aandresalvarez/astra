import SwiftData
import SwiftUI
import ASTRAModels

/// What the pages of routines ask the window to do.
@MainActor
struct RoutinePageActions {
    var openTask: (AgentTask) -> Void = { _ in }
    /// A task of the window's list, also one that is closed.
    var task: (PersistentIdentifier) -> AgentTask? = { _ in nil }
    var openCapabilities: () -> Void = {}
}

/// The section "Routines" of a workspace: the list, one routine, or a new one.
struct RoutinePages: View {
    let workspace: Workspace
    let state: RoutinePagesState
    let capabilityRows: WorkspaceShellCapabilityRows?
    let actions: RoutinePageActions
    /// Builds the pages again: for a routine that came or went, and on a new day
    /// for their "today" and "tomorrow".
    @State private var changes = 0

    var body: some View {
        if workspace.isLive {
            page
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background { WorkspaceRoutinesWatch(workspace: workspace, changes: $changes) }
                .background { RoutineRunsFeed(workspace: workspace, model: state.runs) }
                .background { RoutineStopsFeed(workspace: workspace, state: state, task: actions.task) }
                .onChange(of: Set(workspace.schedules.filter(\.isLive).map(\.id)), initial: true) {
                    state.forgetGone(in: workspace)
                }
                .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged).receive(on: DispatchQueue.main)) { _ in
                    changes += 1
                }
        } else {
            Color.clear
        }
    }

    @ViewBuilder
    private var page: some View {
        switch state.openPage(in: workspace) {
        case .list:
            RoutineListPage(workspace: workspace, state: state, changes: changes)
        case .routine(let routine):
            RoutinePage(
                routine: routine, workspace: workspace, state: state, capabilities: capabilityRows?[workspace],
                actions: actions, changes: changes
            )
            .id(routine.id)
        case .new(let taskID):
            RoutineNewPage(workspace: workspace, state: state, actions: actions, changes: changes)
                .id(taskID)
        }
    }
}

/// What could not be saved, as the first line of a page.
struct RoutineFailureLine: View {
    let state: RoutinePagesState
    let workspaceID: UUID

    var body: some View {
        if let failure = state.failure(in: workspaceID) {
            WorkspaceCapabilityFailureLine(text: failure) { state.hideFailure(in: workspaceID) }
                // The same words again are another failure.
                .id(state.failureCount)
                .onAppear { state.sawFailure(in: workspaceID) }
        }
    }
}

/// The switch of a routine.
struct RoutineSwitch: View {
    let routine: TaskSchedule
    let state: RoutinePagesState
    let workspaceID: UUID
    @Environment(\.modelContext) private var modelContext

    var body: some View {
        if routine.isLive { toggle }
    }

    private var toggle: some View {
        Toggle(isOn: Binding(of: routine, get: { routine.isEnabled }, set: turn)) { Text(routine.name) }
            .labelsHidden()
            .toggleStyle(.switch)
            .controlSize(.small)
            .tint(Stanford.workspaceAccent)
            .help(RoutinePageText.switchHelp(isOn: routine.isEnabled))
            .id(state.failureCount)
    }

    private func turn(_ isOn: Bool) {
        guard routine.isLive else { return }
        state.change(in: workspaceID) { try RoutineEditor(modelContext: modelContext).setOn(isOn, routine) }
    }
}
