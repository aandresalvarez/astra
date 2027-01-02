import SwiftData
import SwiftUI
import ASTRAModels

/// Starts the list of all capabilities when somebody can see it, and tells it
/// and the notices when a workspace is archived, restored, renamed or gets
/// another tile: no event of a capability says so.
struct CapabilityDirectoryFeed: ViewModifier {
    let isShown: Bool
    let workspaces: [Workspace]
    let directory: CapabilityDirectory
    let attention: CapabilityAttentionModel?

    @Environment(\.modelContext) private var modelContext

    func body(content: Content) -> some View {
        content
            .onChange(of: isShown, initial: true) {
                if isShown { directory.start(modelContext: modelContext) }
            }
            .onChange(of: workspaces.filter(\.isLive).map(CapabilityWorkspaceRef.init)) { _, now in
                directory.workspacesChanged()
                for workspace in now where workspace.isArchived { attention?.forget(workspace.id) }
            }
    }
}
