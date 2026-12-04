import Foundation
import SwiftData
import SwiftUI
import ASTRACore
import ASTRAModels
import ASTRAPersistence

/// Keeps `TaskMainView.decisionArtifactPathsCache` current.
///
/// The list this produces used to be a plain computed property feeding
/// `taskDecisionDockPresentation`, which `body` evaluates on every pass — so it
/// re-ran on every keystroke in the composer, at O(artifacts) syscalls a time.
/// `TaskDecisionArtifactPathFilter` has the full account of the cost.
///
/// It follows the same shape as `recomputeHeaderFileItems`: a syscall-free
/// signature gates a `.task(id:)`, the roots are hoisted on the main actor, and
/// the store read and the walk happen in a detached task.
extension TaskMainView {
    /// Cheap, syscall-free signature for the decision dock's artifact list.
    ///
    /// Deliberately coarse. Reading `task.artifacts` here would fault the whole
    /// relationship on every keystroke, and avoiding exactly that is most of
    /// the point — so this leans on the fact that artifacts are reconciled at
    /// run finalize, which moves run identity and status with them. Generated
    /// files count by revision, never by joining every path in the folder.
    var decisionArtifactPathsInputSignature: String {
        let snapshot = threadViewModel.snapshot
        let latestRun = snapshot?.latestRun
        return [
            task.status.rawValue,
            "\(snapshot?.totalRunCount ?? 0)",
            latestRun?.id.uuidString ?? "none",
            latestRun?.status.rawValue ?? "none",
            "\(threadViewModel.generatedFilePathsRevision)"
        ].joined(separator: "|")
    }

    func recomputeDecisionArtifactPaths() async {
        let generatedFilePaths = threadViewModel.generatedFilePaths
        // Not `task.artifacts`: that loads every row whole, contents included,
        // and froze the app for seconds on long tasks. Only the rows this
        // context has not saved are taken here; the store has the rest.
        let owner = task.persistentModelID
        let pending = TaskStoredArtifactPathsReader.pending(ownedBy: owner, in: modelContext)
        let container = modelContext.container
        let access = TaskWorkspaceAccess(task: task)
        let roots = TaskDecisionArtifactPathFilter.Roots(
            workspacePath: access.effectiveWorkspacePath,
            taskFolder: access.taskFolder
        )
        let read = Task.detached(priority: .userInitiated) {
            let context = ModelContext(container)
            context.autosaveEnabled = false
            let storedArtifactPaths = try TaskStoredArtifactPathsReader.paths(
                ownedBy: owner,
                pending: pending,
                modelContext: context
            )
            try Task.checkCancellation()
            return TaskDecisionDockContextBuilder.artifactPaths(
                generatedFilePaths: generatedFilePaths,
                storedArtifactPaths: TaskDecisionArtifactPathFilter.userFacingPaths(
                    storedArtifactPaths: storedArtifactPaths,
                    roots: roots
                )
            )
        }
        do {
            let paths = try await withTaskCancellationHandler { try await read.value } onCancel: { read.cancel() }
            // Under `.task(id:)`: don't apply a result whose inputs are now stale.
            guard !Task.isCancelled, owner == task.persistentModelID else { return }
            decisionArtifactPathsCache = paths
        } catch is CancellationError {
            return
        } catch {
            AppLogger.error("Decision artifact paths could not be read: \(error.localizedDescription)", category: "UI")
        }
    }
}
