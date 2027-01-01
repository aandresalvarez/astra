import Foundation
import SwiftData
import ASTRAModels

/// The rows of a workspace's apps. They name their workspace by ID and have no
/// relationship to it, so nothing deletes them together with it.
enum WorkspaceAppRecords {
    /// The files of the apps stay in the folder of the workspace. The caller
    /// saves, or rolls back.
    @MainActor
    static func delete(ofWorkspace id: UUID, in modelContext: ModelContext) throws {
        for row in try modelContext.fetch(FetchDescriptor<WorkspaceAppRunEvent>(predicate: #Predicate { $0.workspaceID == id })) {
            modelContext.delete(row)
        }
        for row in try modelContext.fetch(FetchDescriptor<WorkspaceAppRun>(predicate: #Predicate { $0.workspaceID == id })) {
            modelContext.delete(row)
        }
        for row in try modelContext.fetch(FetchDescriptor<WorkspaceAppDependencyBinding>(predicate: #Predicate { $0.workspaceID == id })) {
            modelContext.delete(row)
        }
        for row in try modelContext.fetch(FetchDescriptor<WorkspaceAppAutomationState>(predicate: #Predicate { $0.workspaceID == id })) {
            modelContext.delete(row)
        }
        for row in try modelContext.fetch(FetchDescriptor<WorkspaceApp>(predicate: #Predicate { $0.workspaceID == id })) {
            modelContext.delete(row)
        }
    }
}
