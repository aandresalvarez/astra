import SwiftUI
import ASTRAModels

private struct IsWorkspaceArchivedKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    /// True for everything that shows an archived workspace. What starts, changes or deletes something is then
    /// not offered; reading, copying and opening stay. One value, so that a view
    /// deep inside a page does not need to know why.
    var isWorkspaceArchived: Bool {
        get { self[IsWorkspaceArchivedKey.self] }
        set { self[IsWorkspaceArchivedKey.self] = newValue }
    }
}

/// Says to everything inside it whether its workspace is archived. A capability
/// that stopped is no news there either: nothing waits for it.
struct WorkspaceArchiveScope: ViewModifier {
    /// Nil on a page over all workspaces.
    let workspace: Workspace?
    var isOn = true
    @Environment(\.capabilityAttention) private var attention

    static func isArchived(_ workspace: Workspace?) -> Bool {
        guard let workspace, workspace.isLive else { return false }
        return workspace.isArchived
    }

    func body(content: Content) -> some View {
        let isArchived = isOn && Self.isArchived(workspace)
        content
            .environment(\.isWorkspaceArchived, isArchived)
            .environment(\.capabilityAttention, isArchived ? nil : attention)
    }
}
