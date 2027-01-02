import SwiftUI

extension View {
    /// Explains why a folder chosen for the workspace wasn't added.
    func workspaceFolderRefusalAlert(_ message: Binding<String?>) -> some View {
        dismissibleMessageAlert("Folder not added", message: message)
    }

    /// Explains why a task the user deleted is still there.
    func taskDeletionFailureAlert(_ message: Binding<String?>) -> some View {
        dismissibleMessageAlert("Task not deleted", message: message)
    }

    /// Explains why a workspace is where it was before.
    func workspaceArchiveFailureAlert(_ failure: Binding<WorkspaceArchiveModel.Failure?>) -> some View {
        appAlert(item: failure) { AppAlert($0.title, $0.message) }
    }

    private func dismissibleMessageAlert(_ title: String, message: Binding<String?>) -> some View {
        appAlert(item: message) { AppAlert(title, $0) }
    }
}
