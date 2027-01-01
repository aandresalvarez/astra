import SwiftData
import SwiftUI
import ASTRACore
import ASTRAModels
import ASTRAPersistence

/// Where the new tasks of a workspace start, when a person chose another place
/// than its main folder. The choice stays until it is taken back, so the pages
/// about files say it.
struct WorkspaceNewTaskFolder: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case worktree
        /// Another repository of the workspace.
        case folder
        /// Tasks do not fail without it: they start in the main folder.
        case missing
    }

    static let useMainTitle = "Use the main folder"

    let path: String
    let kind: Kind

    var text: String {
        let name = (path as NSString).lastPathComponent
        return switch kind {
        case .worktree: "New tasks start in the worktree “\(name)”."
        case .folder: "New tasks start in the folder “\(name)”."
        case .missing: "The folder “\(name)” is gone, so new tasks start in the main folder."
        }
    }

    /// The stored choice, with what it takes to say what it means.
    struct Choice: Hashable, Sendable {
        let path: String
        let primaryPath: String
        var additionalPaths: [String] = []
    }

    /// Asks the disk, away from the main actor.
    static func read(_ choice: Choice?) async -> WorkspaceNewTaskFolder? {
        guard let choice else { return nil }
        return await Task.detached(priority: .userInitiated) { WorkspaceNewTaskFolder(choice) }.value
    }

    init(path: String, kind: Kind) {
        self.path = path
        self.kind = kind
    }

    init?(_ choice: Choice) {
        path = choice.path
        if !FileManager.default.fileExists(atPath: choice.path) {
            kind = .missing
        } else if GitCheckoutLayout.linkedWorktreeCommonDirectory(containing: choice.path) != nil {
            kind = .worktree
        } else if Self.isOnlyRepository(choice) {
            return nil
        } else {
            kind = .folder
        }
    }

    /// `TaskWorkspaceAccess` starts tasks in the only repository of a workspace
    /// also without a choice, so there is nothing to take back.
    private static func isOnlyRepository(_ choice: Choice) -> Bool {
        guard !WorkspacePathPresentation.isGitRepository(at: choice.primaryPath) else { return false }
        let repositories = choice.additionalPaths.filter { WorkspacePathPresentation.isGitRepository(at: $0) }
        return repositories.map(WorkspacePathPresentation.standardizedPath)
            == [WorkspacePathPresentation.standardizedPath(choice.path)]
    }

    /// Tasks that are there already keep their place.
    @MainActor
    static func useMainFolder(of workspace: Workspace, modelContext: ModelContext) {
        guard workspace.isLive, TaskCodeLocationPin.set(nil, workspace: workspace, task: nil) else { return }
        WorkspacePersistenceCoordinator.saveAndAutoExport(workspace: workspace, modelContext: modelContext)
    }
}

extension WorkspaceNewTaskFolder.Choice {
    /// Nil when new tasks start in the main folder.
    @MainActor
    init?(of workspace: Workspace) {
        guard workspace.isUsingWorktree, let path = workspace.activeWorkingPath else { return nil }
        self.init(path: path, primaryPath: workspace.primaryPath, additionalPaths: workspace.additionalPaths)
    }
}

/// The notice above the folders of the Files page.
struct WorkspaceNewTaskFolderNotice: View {
    let folder: WorkspaceNewTaskFolder
    let useMainFolder: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            WorkspaceNewTaskFolderText(folder: folder)
            WorkspacePageVerb(WorkspaceNewTaskFolder.useMainTitle, action: useMainFolder)
        }
        .padding(.leading, WorkspaceFilesTreeLayout.iconWidth + 12)
        .padding(.bottom, WorkspaceFilesTreeLayout.groupSpacing)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct WorkspaceNewTaskFolderText: View {
    let folder: WorkspaceNewTaskFolder

    var body: some View {
        Text(folder.text)
            .font(Stanford.ui(12))
            .foregroundStyle(Stanford.textSecondary)
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
            .help(folder.path)
    }
}
