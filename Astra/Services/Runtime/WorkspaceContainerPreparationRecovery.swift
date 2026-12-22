import Foundation
import SwiftData
import ASTRACore
import ASTRAModels

/// Ends what an interrupted preparation left in Docker, and then its hold on
/// the checkout.
///
/// A preparation names its containers in the task's receipt before any project
/// code runs in them. Most are confirmed stopped before the run ends. When ASTRA
/// quit in between, or Docker did not answer, this asks again until it does.
/// It runs only while such a receipt exists, and only Docker's own answer
/// changes it.
@MainActor
enum WorkspaceContainerPreparationRecovery {
    static let interval: Duration = .seconds(30)
    private static var work: Task<Void, Never>?

    static func start(in context: ModelContext, cleanup: WorkspaceContainerCleanup = .init()) {
        guard work == nil else { return }
        work = repeating(in: context, cleanup: cleanup, every: interval)
    }

    /// Asks until every receipt is clear. A context does not keep its store
    /// open, and this can outlive whoever started it.
    static func repeating(in context: ModelContext, cleanup: WorkspaceContainerCleanup, every interval: Duration) -> Task<Void, Never> {
        let container = context.container
        return Task {
            defer { work = nil }
            while await !confirm(in: context, cleanup: cleanup) {
                guard (try? await Task.sleep(for: interval)) != nil else { return }
            }
            withExtendedLifetime(container) {}
        }
    }

    /// One pass. True when no receipt names a container any more.
    static func confirm(in context: ModelContext, cleanup: WorkspaceContainerCleanup) async -> Bool {
        let store = RuntimeExecutionOwner.store(in: context)
        // A receipt that cannot be read now may be one of these.
        guard let records = try? store.records() else { return false }
        let held = records.filter { $0.preparationContainers != nil }
        guard !held.isEmpty else { return true }
        var isDone = true
        for record in held {
            // A preparation at work here answers for itself.
            guard !RuntimeExecutionOwner.isActive(taskID: record.taskID, in: context) else { isDone = false; continue }
            var stopped = false
            do {
                stopped = try await RuntimeReservationRelease.endPreparation(of: record, store: store, context: context) {
                    var all = true
                    for container in record.preparationContainers ?? [] {
                        guard let docker = await cleanup.docker(at: container.endpoint),
                              await cleanup.confirmStopped(container.name, docker: docker) else { all = false; continue }
                    }
                    return all
                }
            } catch {}
            if !stopped { isDone = false }
            AppLogger.audit(.runtimeStreamDebug, category: "Worker", taskID: record.taskID, fields: [
                "event": "workspace_container_preparation", "result": stopped ? "confirmed_stopped" : "unconfirmed"
            ], level: .debug)
        }
        // A hold taken while Docker was being asked belongs to this pass too:
        // its own request to start found this one at work and started nothing.
        guard isDone, let now = try? store.records() else { return false }
        return !now.contains { $0.preparationContainers != nil }
    }
}
