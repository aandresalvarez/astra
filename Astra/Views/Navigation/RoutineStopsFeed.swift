import SwiftData
import SwiftUI
import ASTRAModels

/// Finds out why the last run of a routine failed, for the runs that
/// `CapabilityAttentionModel` does not follow: it knows the failed tasks that
/// are open, and a run that gives its answer to another task closes its own.
///
/// Put it behind a page of routines. It draws nothing.
struct RoutineStopsFeed: View {
    let workspace: Workspace
    let state: RoutinePagesState
    let task: (PersistentIdentifier) -> AgentTask?
    @Environment(\.capabilityAttention) private var attention

    var body: some View {
        let failed = failedRuns
        Color.clear
            .onChange(of: failed, initial: true) { read(failed) }
            .accessibilityHidden(true)
    }

    private var failedRuns: Set<PersistentIdentifier> {
        guard let attention, workspace.isInUse else { return [] }
        return Set(workspace.schedules.compactMap { routine in
            guard routine.isLive, let last = state.runs.runs(of: routine).first, last.state == .failed,
                  let ran = last.ran, attention.stops.byTask[ran] == nil else { return nil }
            return ran
        })
    }

    private func read(_ failed: Set<PersistentIdentifier>) {
        guard workspace.isLive, let container = workspace.modelContext?.container else { return }
        // What the last check of the workspace saw can be older than the stop.
        state.stops.onNewStops = { [weak attention, workspace] _ in attention?.recheck(workspace, isForced: true) }
        state.stops.update(
            candidates: failed.compactMap(task).filter(\.isLive).map {
                CapabilityStopReader.Candidate(
                    owner: $0.persistentModelID, taskID: $0.id, workspaceID: workspace.id, updatedAt: $0.updatedAt
                )
            },
            container: container
        )
    }
}
