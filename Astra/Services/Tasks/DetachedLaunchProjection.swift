import Foundation
import SwiftData
import ASTRAModels

/// Owns an unmanaged launch graph. SwiftData's inverse relationships keep
/// detached task/event/run graphs alive even after the last plain task reference
/// is dropped (`UnmanagedGraphRelease`). Keep this owner (not just `task`) for
/// every asynchronous user.
@MainActor
final class DetachedLaunchProjection {
    let task: AgentTask

    init(_ snapshot: AgentTaskLaunchSnapshot, from source: AgentTask, history: DetachedLaunchHistory = .launchRules) {
        task = TaskExecutionLaunchSnapshotApplicator.detachedTask(snapshot, from: source, history: history)
    }

    isolated deinit {
        UnmanagedGraphRelease.release([task], storedNodes: .abort)
        // The plugin skills, tools and account copies its resolutions built
        // (`UnmanagedResolutionGraphs`) are released with it.
        UnmanagedGraphRelease.release(UnmanagedResolutionGraphs.take(ownedBy: task), storedNodes: .skip)
    }
}
