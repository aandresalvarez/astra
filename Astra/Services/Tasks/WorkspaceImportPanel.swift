import AppKit
import Foundation

struct WorkspaceImportPanelConfiguration: Equatable {
    var canChooseDirectories: Bool
    var canChooseFiles: Bool
    var allowsMultipleSelection: Bool
    var message: String
    var prompt: String

    static let workspaceImport = WorkspaceImportPanelConfiguration(
        canChooseDirectories: true,
        canChooseFiles: true,
        allowsMultipleSelection: true,
        message: "Select workspace folders, config files, a .astra-share package, or a parent Workspaces folder",
        prompt: "Import"
    )

    @MainActor
    func apply(to panel: NSOpenPanel) {
        panel.canChooseDirectories = canChooseDirectories
        panel.canChooseFiles = canChooseFiles
        panel.allowsMultipleSelection = allowsMultipleSelection
        panel.message = message
        panel.prompt = prompt
    }
}

@MainActor
enum WorkspaceImportPanel {
    static func selectedURLs(configuration: WorkspaceImportPanelConfiguration = .workspaceImport) -> [URL] {
        let panel = NSOpenPanel()
        configuration.apply(to: panel)
        guard panel.runModal() == .OK else { return [] }
        return panel.urls
    }
}

@MainActor
enum WorkspaceDuplicateActionPrompt {
    static func ask(
        name: String,
        existingTaskCount: Int
    ) -> TaskLifecycleCoordinator.DuplicateAction {
        var answer = TaskLifecycleCoordinator.DuplicateAction.skip
        alert(name: name, existingTaskCount: existingTaskCount) { answer = $0 }.runModal()
        return answer
    }

    /// Replace deletes the workspace that is there, with its tasks.
    static func alert(
        name: String, existingTaskCount: Int, answer: @escaping @MainActor (TaskLifecycleCoordinator.DuplicateAction) -> Void
    ) -> AppAlert {
        AppAlert(
            "Workspace \"\(name)\" already exists",
            "The existing workspace has \(existingTaskCount) task(s). What would you like to do?"
        ) {
            AppAlertButton("Replace", role: .destructive) { answer(.replace) }
            AppAlertButton("Keep Both") { answer(.duplicate) }
            AppAlertButton("Skip", role: .cancel) { answer(.skip) }
        }
    }
}
