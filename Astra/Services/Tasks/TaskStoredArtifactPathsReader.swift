import Foundation
import SwiftData
import ASTRAModels

/// The paths of a task's artifact rows, read without loading its artifact list.
///
/// `task.artifacts` loads every row whole, and a tool write keeps the file it
/// wrote on its row: a long task holds tens of thousands of rows and their
/// contents. Reading that list on the main actor whenever a run ended froze the
/// app for seconds. Saved rows are read here instead, with a fresh context and
/// only their paths, off the main actor. A fresh context cannot see what the
/// main context has not saved, so the caller collects those rows first with
/// `pending(ownedBy:in:)`; between them the two give what `task.artifacts`
/// gave, in the order the store keeps.
enum TaskStoredArtifactPathsReader {
    /// What the main context holds unsaved for one task.
    struct Pending: Sendable {
        /// Current paths of the task's inserted and changed rows.
        var paths: [String] = []
        /// Saved rows whose stored path no longer counts: changed or deleted.
        var superseded: Set<PersistentIdentifier> = []
    }

    /// Costs as many rows as the context holds unsaved, not the task's history.
    @MainActor
    static func pending(ownedBy owner: PersistentIdentifier, in context: ModelContext) -> Pending {
        var pending = Pending()
        for model in context.insertedModelsArray + context.changedModelsArray {
            guard let artifact = model as? Artifact else { continue }
            pending.superseded.insert(artifact.persistentModelID)
            if artifact.task?.persistentModelID == owner {
                pending.paths.append(artifact.path)
            }
        }
        for model in context.deletedModelsArray {
            if let artifact = model as? Artifact {
                pending.superseded.insert(artifact.persistentModelID)
            }
        }
        return pending
    }

    /// Saved rows from `modelContext`, which should be a fresh context off the
    /// main actor, followed by `pending`.
    static func paths(
        ownedBy owner: PersistentIdentifier,
        pending: Pending = Pending(),
        modelContext: ModelContext
    ) throws -> [String] {
        var descriptor = FetchDescriptor<Artifact>(predicate: TaskOwnerPredicate.pick(
            for: owner,
            in: modelContext,
            indexed: TaskOwnerPredicate.artifacts(ownedBy: owner),
            portable: #Predicate<Artifact> { $0.task?.persistentModelID == owner }
        ))
        descriptor.propertiesToFetch = [\.path]
        var paths: [String] = []
        try modelContext.enumerate(descriptor, batchSize: 512) { artifact in
            try Task.checkCancellation()
            guard !pending.superseded.contains(artifact.persistentModelID) else { return }
            paths.append(artifact.path)
        }
        return paths + pending.paths
    }
}
