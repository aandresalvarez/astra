import AppKit
import SwiftUI
import ASTRAModels

/// One drag of a workspace in the bar. SwiftUI does not report the end of a
/// drag on macOS, so a watchdog on the mouse button ends it, as in the sidebar.
@MainActor
@Observable
final class WorkspaceBarReorder {
    private var session = WorkspaceSidebarDragSessionState()
    private var sourceIsStarred = false
    @ObservationIgnored private let watchdog = SidebarDragReleaseWatchdog()

    func begin(_ workspace: Workspace) -> NSItemProvider {
        session.begin(sourceID: workspace.id)
        sourceIsStarred = workspace.isStarred
        watchdog.start { [weak self] in self?.end() }
        return WorkspaceSidebarDragPayload.provider(for: workspace.id)
    }

    func end() {
        watchdog.stop()
        session.end()
    }

    func isTarget(_ workspace: Workspace) -> Bool { session.dropTargetID == workspace.id }

    /// A drop never adds or removes a star, so a row of the other group is no
    /// target.
    func setTarget(_ workspace: Workspace, isTargeted: Bool) {
        if isTargeted {
            guard session.isActive, sourceIsStarred == workspace.isStarred else { return }
            session.setDropTarget(workspace.id)
        } else if isTarget(workspace) {
            session.setDropTarget(nil)
        }
    }

    /// Text drags of tasks and cards land here too; only a drag that started
    /// in this bar is taken.
    func drop(_ providers: [NSItemProvider], onto workspace: Workspace, move: @escaping (UUID, UUID) -> Void) -> Bool {
        guard session.isActive else { return false }
        let targetID = workspace.id
        return WorkspaceSidebarDragPayload.loadWorkspaceID(from: providers) { [weak self] sourceID in
            self?.end()
            if let sourceID { move(sourceID, targetID) }
        }
    }
}

extension View {
    /// Goes on the label of the row's button, which keeps the click.
    @ViewBuilder
    func workspaceBarDragSource(_ workspace: Workspace, reorder: WorkspaceBarReorder?) -> some View {
        if let reorder {
            onDrag { reorder.begin(workspace) }
        } else {
            self
        }
    }

    @ViewBuilder
    func workspaceBarDropTarget(
        _ workspace: Workspace,
        reorder: WorkspaceBarReorder?,
        move: @escaping (UUID, UUID) -> Void
    ) -> some View {
        if let reorder {
            onDrop(
                of: [WorkspaceSidebarDragPayload.type],
                isTargeted: Binding(
                    get: { reorder.isTarget(workspace) },
                    set: { reorder.setTarget(workspace, isTargeted: $0) }
                )
            ) { reorder.drop($0, onto: workspace, move: move) }
            .overlay(alignment: .top) {
                if reorder.isTarget(workspace) {
                    Capsule().fill(Stanford.lagunita).frame(height: 2)
                }
            }
        } else {
            self
        }
    }
}
