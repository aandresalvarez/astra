import Foundation
import ASTRAModels

struct ContentWorkspaceSelectionPersistence: Equatable {
    let workspaceID: String
    let workspacePath: String

    static let empty = ContentWorkspaceSelectionPersistence(workspaceID: "", workspacePath: "")
}

enum ContentSelectionResolver {
    /// Every workspace-scoped surface (pages, Details, Configure and Workspace
    /// sheets) mounts behind this value, so a deleted or detached workspace
    /// resolves to `nil` here rather than being handed to a view that would
    /// trap reading it (see `isLive`).
    static func effectiveWorkspace(selectedTask: AgentTask?, selectedWorkspace: Workspace?) -> Workspace? {
        let liveTask = selectedTask.flatMap { $0.isLive ? $0 : nil }
        let workspace = liveTask?.workspace ?? selectedWorkspace
        guard let workspace, workspace.isLive else { return nil }
        return workspace
    }

    static func workspace(for app: WorkspaceApp?, in workspaces: [Workspace]) -> Workspace? {
        guard let app else { return nil }
        return workspace(id: app.workspaceID, in: workspaces)
    }

    static func workspace(id: UUID?, in workspaces: [Workspace]) -> Workspace? {
        guard let id else { return nil }
        return workspaces.first { $0.id == id }
    }
}

enum ContentWorkspaceSelectionResolver {
    static func restoredWorkspace(
        workspaces: [Workspace],
        currentSelection: Workspace?,
        lastSelectedWorkspaceID: String,
        lastSelectedWorkspacePath: String
    ) -> Workspace? {
        guard !workspaces.isEmpty else { return nil }

        if let currentSelection,
           workspaces.contains(where: { $0.id == currentSelection.id }) {
            return currentSelection
        }

        // An archived workspace opens only when the person asks for it, unless
        // there is nothing else to show.
        let inUse = workspaces.filter { !$0.isArchived }
        return inUse.first(where: { $0.id.uuidString == lastSelectedWorkspaceID }) ??
            inUse.first(where: { $0.primaryPath == lastSelectedWorkspacePath }) ??
            inUse.first ?? workspaces.first
    }
}

enum ContentDetailPresentation: Equatable {
    case draftTask
    case existingTask
    case workspaceApp
    case workspaceAppStudio
    case workspaceHome
    case noWorkspace

    static func resolve(
        selectedTask: AgentTask?,
        effectiveWorkspace: Workspace?,
        selectedWorkspaceApp: WorkspaceApp? = nil,
        isComposingWorkspaceApp: Bool = false,
        isArchived: Bool = false
    ) -> ContentDetailPresentation {
        if let selectedTask {
            return selectedTask.status == .draft ? .draftTask : .existingTask
        }

        guard let effectiveWorkspace else {
            return .noWorkspace
        }

        // The Studio builds an app, and in an archived workspace there is only
        // something to read.
        if isComposingWorkspaceApp, !isArchived {
            return .workspaceAppStudio
        }

        if let selectedWorkspaceApp, !(isArchived && selectedWorkspaceApp.lifecycleStatus == .draft) {
            return selectedWorkspaceApp.lifecycleStatus == .draft ? .workspaceAppStudio : .workspaceApp
        }

        // The pages of a workspace hold the new-task composer themselves.
        return .workspaceHome
    }
}

struct ContentWorkspaceSelectionUpdate {
    enum WorkspaceAppSurfacePolicy {
        case clear
        case preserveIfWorkspaceMatches
    }

    let selectedTask: AgentTask?
    let selectedWorkspace: Workspace?
    let isComposingTask: Bool
    let workspaceAppSurfacePolicy: WorkspaceAppSurfacePolicy
}

@MainActor
struct ContentWorkspaceSelectionCoordinator {
    let selectedTask: AgentTask?
    let selectedWorkspace: Workspace?
    let isComposingTask: Bool

    func restore(workspace restored: Workspace?) -> ContentWorkspaceSelectionUpdate {
        guard let restored else {
            return ContentWorkspaceSelectionUpdate(
                selectedTask: nil,
                selectedWorkspace: nil,
                isComposingTask: false,
                workspaceAppSurfacePolicy: .preserveIfWorkspaceMatches
            )
        }

        return ContentWorkspaceSelectionUpdate(
            selectedTask: selectedTask,
            selectedWorkspace: restored,
            isComposingTask: isComposingTask,
            workspaceAppSurfacePolicy: .preserveIfWorkspaceMatches
        )
    }

    func open(workspace: Workspace) -> ContentWorkspaceSelectionUpdate {
        ContentWorkspaceSelectionUpdate(
            selectedTask: nil,
            selectedWorkspace: workspace,
            isComposingTask: false,
            workspaceAppSurfacePolicy: .clear
        )
    }

    func open(task: AgentTask) -> ContentWorkspaceSelectionUpdate {
        ContentWorkspaceSelectionUpdate(
            selectedTask: task,
            selectedWorkspace: task.workspace ?? selectedWorkspace,
            isComposingTask: false,
            workspaceAppSurfacePolicy: .clear
        )
    }

    func create(workspace: Workspace) -> ContentWorkspaceSelectionUpdate {
        ContentWorkspaceSelectionUpdate(
            selectedTask: selectedTask,
            selectedWorkspace: workspace,
            isComposingTask: isComposingTask,
            workspaceAppSurfacePolicy: .preserveIfWorkspaceMatches
        )
    }

    func importWorkspace(_ workspace: Workspace?) -> ContentWorkspaceSelectionUpdate {
        ContentWorkspaceSelectionUpdate(
            selectedTask: selectedTask,
            selectedWorkspace: workspace ?? selectedWorkspace,
            isComposingTask: isComposingTask,
            workspaceAppSurfacePolicy: .preserveIfWorkspaceMatches
        )
    }

    func delete(workspace deleted: Workspace, nextWorkspace: Workspace?) -> ContentWorkspaceSelectionUpdate {
        deleting(deleted)(nextWorkspace)
    }

    /// What the window shows once this workspace is deleted, asked before: the
    /// workspace and its tasks cannot be read afterwards.
    func deleting(_ workspace: Workspace) -> (_ nextWorkspace: Workspace?) -> ContentWorkspaceSelectionUpdate {
        let deletedCurrentWorkspace = selectedWorkspace?.id == workspace.id
        let deletedSelectedTaskWorkspace = selectedTask?.workspace?.id == workspace.id

        return { nextWorkspace in
            ContentWorkspaceSelectionUpdate(
                selectedTask: deletedSelectedTaskWorkspace ? nil : selectedTask,
                selectedWorkspace: deletedCurrentWorkspace ? nextWorkspace : selectedWorkspace,
                isComposingTask: deletedSelectedTaskWorkspace ? false : isComposingTask,
                workspaceAppSurfacePolicy: .preserveIfWorkspaceMatches
            )
        }
    }
}

@MainActor
struct ContentSceneCoordinator {
    let workspaces: [Workspace]
    let selectedTask: AgentTask?
    let selectedWorkspace: Workspace?
    let lastSelectedWorkspaceID: String
    let lastSelectedWorkspacePath: String

    var effectiveWorkspace: Workspace? {
        ContentSelectionResolver.effectiveWorkspace(
            selectedTask: selectedTask,
            selectedWorkspace: selectedWorkspace
        )
    }

    var effectiveWorkspaceID: UUID? {
        effectiveWorkspace?.id
    }

    func workspace(for app: WorkspaceApp?) -> Workspace? {
        ContentSelectionResolver.workspace(for: app, in: workspaces)
    }

    func workspace(id: UUID?) -> Workspace? {
        ContentSelectionResolver.workspace(id: id, in: workspaces)
    }

    var workspaceSelectionSignature: String {
        workspaces
            .map { "\($0.id.uuidString)|\($0.primaryPath)" }
            .joined(separator: ",")
    }

    func restoredWorkspace() -> Workspace? {
        ContentWorkspaceSelectionResolver.restoredWorkspace(
            workspaces: workspaces,
            currentSelection: selectedWorkspace,
            lastSelectedWorkspaceID: lastSelectedWorkspaceID,
            lastSelectedWorkspacePath: lastSelectedWorkspacePath
        )
    }

    func persistence(for workspace: Workspace?) -> ContentWorkspaceSelectionPersistence {
        guard let workspace else { return .empty }
        return ContentWorkspaceSelectionPersistence(
            workspaceID: workspace.id.uuidString,
            workspacePath: workspace.primaryPath
        )
    }
}
