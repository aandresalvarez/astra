import Foundation
import SwiftData
import ASTRAModels
import ASTRAPersistence

struct AstraWorkspaceIntentRecord: Equatable, Sendable {
    let id: UUID
    let name: String
    let primaryPath: String
    let icon: String
    let isArchived: Bool
}

struct AstraTaskIntentRecord: Equatable, Sendable {
    let id: UUID
    let title: String
    let workspaceID: UUID?
    let workspaceName: String
    let status: TaskStatus
    let isDone: Bool
    let updatedAt: Date
    /// Its workspace is archived.
    let isArchived: Bool
}

enum AstraIntentDataSource {
    @MainActor
    static func workspaceRecords() throws -> [AstraWorkspaceIntentRecord] {
        let context = try makeContext()
        let descriptor = FetchDescriptor<Workspace>(
            sortBy: [SortDescriptor(\.name)]
        )
        return try context.fetch(descriptor).map { workspace in
            AstraWorkspaceIntentRecord(
                id: workspace.id,
                name: workspace.name,
                primaryPath: workspace.primaryPath,
                icon: workspace.icon,
                isArchived: workspace.isArchived
            )
        }
    }

    @MainActor
    static func taskRecords() throws -> [AstraTaskIntentRecord] {
        let context = try makeContext()
        let descriptor = FetchDescriptor<AgentTask>(
            sortBy: [SortDescriptor(\.updatedAt, order: .reverse)]
        )
        return try context.fetch(descriptor).map { task in
            let workspace = task.workspace
            return AstraTaskIntentRecord(
                id: task.id,
                title: task.title,
                workspaceID: workspace?.id,
                workspaceName: workspace?.name ?? "No Workspace",
                status: task.status,
                isDone: task.isDone,
                updatedAt: task.updatedAt,
                isArchived: workspace?.isArchived ?? false
            )
        }
    }

    @MainActor
    private static func makeContext() throws -> ModelContext {
        // Intent queries are readers only. They must never bootstrap a store,
        // migrate a legacy path, or trigger the app's recovery workflow while
        // the primary ASTRA process owns the writable store.
        guard let storeURL = WorkspaceRecoveryService.existingPersistentStoreURL() else {
            throw CocoaError(.fileNoSuchFile)
        }
        let config = ModelConfiguration(url: storeURL, allowsSave: false)
        let container = try ModelContainer(
            for: ASTRASchema.current,
            migrationPlan: ASTRAMigrationPlan.self,
            configurations: [config]
        )
        return ModelContext(container)
    }
}
