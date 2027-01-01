import AppKit
import SwiftData
import SwiftUI
import ASTRACore
import ASTRAModels
import ASTRAPersistence

/// How a person changes the folders of a workspace.
@MainActor
enum WorkspaceFolderEditing {
    static let addTitle = "Add folder"

    /// Asks for a folder and adds it. Returns why it was refused, if it was.
    static func chooseFolder(for workspace: Workspace, modelContext: ModelContext) -> String? {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.message = "Choose a folder the agent can also read from or execute in"
        panel.prompt = "Add Folder"
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        let outcome = WorkspaceConfiguredRoots.addAdditionalPaths([url.path], to: workspace)
        if outcome == .updated { workspace.markConfigurationChanged(modelContext: modelContext) }
        return outcome.refusalMessage
    }

    /// The question to ask before an added folder leaves the workspace.
    static func removal(
        of path: String, from workspace: Workspace, modelContext: ModelContext
    ) -> PendingWorkspaceSetupDeletion {
        PendingWorkspaceSetupDeletion(
            title: "Remove folder?",
            message: "\(path) will no longer be available to the agent. The folder itself is not deleted.",
            confirmTitle: "Remove",
            perform: { remove(path, from: workspace, modelContext: modelContext) }
        )
    }

    private static func remove(_ path: String, from workspace: Workspace, modelContext: ModelContext) {
        let remaining = remainingPaths(afterRemoving: path, from: workspace.additionalPaths)
        guard remaining.count != workspace.additionalPaths.count else { return }
        workspace.additionalPaths = remaining
        workspace.markConfigurationChanged(modelContext: modelContext)
    }

    /// Without every spelling of the same folder.
    static func remainingPaths(afterRemoving path: String, from additionalPaths: [String]) -> [String] {
        let removedPath = WorkspacePathPresentation.standardizedPath(path)
        guard !removedPath.isEmpty else { return additionalPaths }
        return additionalPaths.filter { WorkspacePathPresentation.standardizedPath($0) != removedPath }
    }
}

private extension Workspace {
    @MainActor
    func markConfigurationChanged(modelContext: ModelContext) {
        updatedAt = Date()
        WorkspacePersistenceCoordinator.scheduleAutoExport(workspace: self, modelContext: modelContext)
    }
}

extension View {
    /// Asks before something leaves the workspace.
    func workspaceSetupDeletionDialog(_ pending: Binding<PendingWorkspaceSetupDeletion?>) -> some View {
        confirmationDialog(
            pending.wrappedValue?.title ?? "",
            isPresented: Binding(
                get: { pending.wrappedValue != nil },
                set: { presented in if !presented { pending.wrappedValue = nil } }
            ),
            titleVisibility: .visible,
            presenting: pending.wrappedValue
        ) { deletion in
            Button(deletion.confirmTitle, role: .destructive) {
                deletion.perform()
                pending.wrappedValue = nil
            }
            Button("Cancel", role: .cancel) {
                pending.wrappedValue = nil
            }
        } message: { deletion in
            Text(deletion.message)
        }
    }
}

struct PendingWorkspaceSetupDeletion: Identifiable {
    let id = UUID()
    let title: String
    let message: String
    let confirmTitle: String
    let perform: () -> Void
}
