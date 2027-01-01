import SwiftUI
import ASTRACore
import ASTRAModels

/// The question before a workspace is removed: what ASTRA deletes, and what
/// stays on the Mac. Every place that removes a workspace asks with these words.
struct WorkspaceRemovalQuestion: Equatable {
    static let verb = "Remove"

    let title: String
    let message: String

    init(workspaceName: String, taskCount: Int, folder: String, otherFolderCount: Int = 0) {
        title = "Remove “\(workspaceName)” from ASTRA?"
        message = [
            Self.whatGoes(taskCount: taskCount),
            Self.whatStays(folder: folder, otherFolderCount: otherFolderCount)
        ].joined(separator: "\n\n")
    }

    @MainActor
    init(_ workspace: Workspace) {
        let folders = WorkspacePathPresentation.descriptors(
            primaryPath: workspace.primaryPath, additionalPaths: workspace.additionalPaths
        )
        let main = folders.first { $0.role == .primary }
        self.init(
            workspaceName: workspace.name,
            // Drafts too: they go with the others, although the board hides them.
            taskCount: workspace.tasks.count,
            folder: main?.abbreviatedPath ?? "",
            otherFolderCount: folders.count - (main == nil ? 0 : 1)
        )
    }

    private static func whatGoes(taskCount: Int) -> String {
        let tasks = switch taskCount {
        case 0: ""
        case 1: "its task, "
        default: "its \(taskCount.formatted()) tasks, "
        }
        return "ASTRA deletes this workspace with \(tasks)its settings and its saved keys. You can’t undo this."
    }

    private static func whatStays(folder: String, otherFolderCount: Int) -> String {
        guard !folder.isEmpty else { return "Your files stay on this Mac." }
        let others = switch otherFolderCount {
        case ..<1: ""
        case 1: " and its other folder"
        default: " and its \(otherFolderCount) other folders"
        }
        return "Your files stay on this Mac, in \(folder)\(others)."
    }
}

/// Keeps alert type inference separate from the large view trees that ask. They
/// still own the pending workspace through this binding.
struct WorkspaceRemovalConfirmation: ViewModifier {
    @Binding var pendingWorkspace: Workspace?
    let onRemove: ((Workspace) -> Void)?

    var isPresented: Binding<Bool> {
        Binding<Bool>(
            get: { pendingWorkspace != nil },
            set: { if !$0 { cancel() } }
        )
    }

    func body(content: Content) -> some View {
        let question = pendingWorkspace.flatMap { $0.isLive ? WorkspaceRemovalQuestion($0) : nil }
        content.alert(question?.title ?? "", isPresented: isPresented) {
            Button("Cancel", role: .cancel, action: cancel)
            Button(WorkspaceRemovalQuestion.verb, role: .destructive, action: confirm)
        } message: {
            Text(question?.message ?? "")
        }
    }

    func cancel() {
        pendingWorkspace = nil
    }

    /// Forgets the workspace before it is deleted: the question must not read
    /// it again after that.
    func confirm() {
        let workspace = pendingWorkspace
        pendingWorkspace = nil
        if let workspace { onRemove?(workspace) }
    }
}
