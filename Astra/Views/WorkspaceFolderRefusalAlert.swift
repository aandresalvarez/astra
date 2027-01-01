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

    func workspaceDeletionFailureAlert(_ message: Binding<String?>) -> some View {
        dismissibleMessageAlert("Workspace not deleted", message: message)
    }

    /// Explains why a workspace is where it was before.
    func workspaceArchiveFailureAlert(_ failure: Binding<WorkspaceArchiveModel.Failure?>) -> some View {
        dismissibleMessageAlert("\(failure.wrappedValue?.title ?? "")", message: Binding(
            get: { failure.wrappedValue?.message },
            set: { if $0 == nil { failure.wrappedValue = nil } }
        ))
    }

    private func dismissibleMessageAlert(_ title: LocalizedStringKey, message: Binding<String?>) -> some View {
        alert(title, isPresented: Binding(
            get: { message.wrappedValue != nil },
            set: { if !$0 { message.wrappedValue = nil } }
        )) {
            Button("OK", role: .cancel) { message.wrappedValue = nil }
        } message: {
            Text(message.wrappedValue ?? "")
        }
    }
}
