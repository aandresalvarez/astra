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

private struct WorkspaceDocumentStoreKey: EnvironmentKey {
    static let defaultValue: ShelfMarkdownSessionStore? = nil
}

extension EnvironmentValues {
    /// The open documents of the window, for the questions about unsaved text.
    /// Nil without workspace navigation: then removing a workspace does not ask.
    var workspaceDocumentStore: ShelfMarkdownSessionStore? {
        get { self[WorkspaceDocumentStoreKey.self] }
        set { self[WorkspaceDocumentStoreKey.self] = newValue }
    }
}

/// Keeps alert type inference separate from the large view trees that ask. They
/// still own the pending workspace through this binding.
struct WorkspaceRemovalConfirmation: ViewModifier {
    @Binding var pendingWorkspace: Workspace?
    let onRemove: ((Workspace) -> Void)?
    @Environment(\.workspaceDocumentStore) private var documentStore
    @State private var failure: WorkspaceUnsavedWork.Failure?

    init(pendingWorkspace: Binding<Workspace?>, onRemove: ((Workspace) -> Void)?) {
        _pendingWorkspace = pendingWorkspace
        self.onRemove = onRemove
    }

    var isPresented: Binding<Bool> {
        Binding<Bool>(
            get: { pendingWorkspace != nil },
            set: { if !$0 { cancel() } }
        )
    }

    func body(content: Content) -> some View {
        let workspace = pendingWorkspace.flatMap { $0.isLive ? $0 : nil }
        let question = workspace.map { WorkspaceRemovalQuestion($0) }
        let unsaved = workspace.map { unsavedWork(of: $0, in: documentStore) } ?? WorkspaceUnsavedWork()
        content.alert(question?.title ?? "", isPresented: isPresented) {
            Button("Cancel", role: .cancel, action: cancel)
            if !unsaved.isEmpty {
                Button("Save and remove") { confirm(saving: unsaved) }
            }
            Button(WorkspaceRemovalQuestion.verb, role: .destructive, action: confirm)
        } message: {
            let message = question?.message ?? ""
            Text(unsaved.isEmpty ? message : "\(unsaved.removalNote)\n\n\(message)")
        }
        .alert(
            failure?.title ?? "",
            isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(failure?.reason ?? "")
        }
    }

    /// Only documents: they stay on the Mac without what was not saved. The
    /// unsaved instructions go with the workspace either way.
    func unsavedWork(of workspace: Workspace, in store: ShelfMarkdownSessionStore?) -> WorkspaceUnsavedWork {
        let session = store?.openSession(forWorkspaceID: workspace.id, ownerID: workspace.persistentModelID)
        return .documents(in: session.map { [$0] } ?? [])
    }

    /// A file that cannot be written keeps the workspace.
    func confirm(saving unsaved: WorkspaceUnsavedWork) {
        if let failure = unsaved.save() {
            cancel()
            self.failure = failure
        } else {
            confirm()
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
