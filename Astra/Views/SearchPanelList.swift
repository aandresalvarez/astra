import Foundation
import SwiftData
import ASTRAModels

/// One row of the search panel. Its values are copied when the list is made, so
/// a row can draw itself once more after its model was deleted.
@MainActor
struct SearchPanelRow: Identifiable {
    enum Target {
        case workspace(Workspace)
        case task(AgentTask)
    }

    let target: Target
    /// The one of the store: imported copies of a task share their `UUID`.
    let id: PersistentIdentifier
    let title: String
    /// The workspace the row belongs to: of a task, or the row itself.
    let workspaceName: String?
    let workspaceID: UUID?
    let isUnread: Bool
    let hasNewResult: Bool
    /// Pinned for a task, starred for a workspace.
    let isMarked: Bool

    init(_ workspace: Workspace) {
        target = .workspace(workspace)
        id = workspace.persistentModelID
        title = workspace.name
        workspaceName = title
        workspaceID = workspace.id
        isUnread = false
        hasNewResult = false
        isMarked = workspace.isStarred
    }

    init(_ task: AgentTask) {
        let workspace = task.workspace
        target = .task(task)
        id = task.persistentModelID
        title = task.title
        workspaceName = workspace?.name
        workspaceID = workspace?.id
        isUnread = task.shouldShowUnread
        hasNewResult = NewResultDot.isShown(for: task)
        isMarked = task.isPinned
    }

    var isTask: Bool {
        if case .task = target { return true }
        return false
    }
}

/// What the search panel shows for one text, in the order of the arrow keys.
@MainActor
struct SearchPanelList {
    enum Group: Hashable {
        case pinned, recent, workspaces, tasks

        var title: String {
            switch self {
            case .pinned: "Pinned"
            case .recent: "Recent tasks"
            case .workspaces: "Workspaces"
            case .tasks: "Tasks"
            }
        }
    }

    struct Section: Identifiable {
        let group: Group
        let rows: [SearchPanelRow]
        var id: Group { group }
    }

    /// The text without the spaces around it.
    let query: String
    /// Without the empty ones.
    let sections: [Section]
    let rows: [SearchPanelRow]
    let rowIDs: [PersistentIdentifier]

    init(searchText: String, sections: [Section]) {
        query = Self.query(of: searchText)
        self.sections = sections.filter { !$0.rows.isEmpty }
        rows = self.sections.flatMap(\.rows)
        rowIDs = rows.map(\.id)
    }

    static func query(of searchText: String) -> String {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func row(_ id: PersistentIdentifier?) -> SearchPanelRow? {
        rows.first { $0.id == id }
    }
}
