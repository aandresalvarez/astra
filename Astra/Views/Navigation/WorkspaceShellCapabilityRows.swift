import SwiftUI
import ASTRAModels

/// The capabilities that are on in the selected workspace: loaded once for the
/// header, and read by Overview and the Capabilities page.
@MainActor
@Observable
final class WorkspaceShellCapabilityRows {
    private struct Loaded: Equatable {
        let workspaceID: UUID
        let activation: WorkspaceCapabilityActivationState
        let rows: [WorkspaceHomeCapabilityRow]
    }

    private var loaded: Loaded?

    /// The rows of a workspace, nil while they load.
    subscript(workspace: Workspace) -> [WorkspaceHomeCapabilityRow]? {
        get {
            guard workspace.isLive, let loaded, loaded.workspaceID == workspace.id else { return nil }
            return loaded.rows
        }
        set {
            let new = workspace.isLive ? newValue.map {
                Loaded(
                    workspaceID: workspace.id,
                    activation: WorkspaceCapabilityActivation.state(of: workspace),
                    rows: $0
                )
            } : nil
            if new != loaded { loaded = new }
        }
    }

    /// Whether the rows are the ones of `workspace` and nothing was turned on or
    /// off in it since.
    func isCurrent(for workspace: Workspace) -> Bool {
        guard workspace.isLive, let loaded, loaded.workspaceID == workspace.id else { return false }
        return loaded.activation == WorkspaceCapabilityActivation.state(of: workspace)
    }
}

/// Fills `WorkspaceShellCapabilityRows`. It is a view of its own, compared by
/// what it loads: a view with queries is never equal to its copy, so as a
/// modifier of the row it would run at each pass of the header.
struct WorkspaceShellCapabilityLoader: View, Equatable {
    let workspace: Workspace
    let rows: WorkspaceShellCapabilityRows

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.workspace === rhs.workspace && lhs.rows === rhs.rows
    }

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .accessibilityHidden(true)
            // A key path and not two closures: those run the loader at every
            // update of the window.
            .modifier(WorkspaceCapabilityRowsLoader(
                workspace: workspace, rows: Bindable(rows)[dynamicMember: \.[workspace]]
            ))
    }
}
