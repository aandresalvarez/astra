import Foundation
import ASTRAModels

/// Where the Capabilities page of a workspace leads. Every page behind it knows
/// the workspace, so it can offer the way back.
@MainActor
struct WorkspaceCapabilityRoutes {
    /// Every capability of this Mac, and the ones that can be added.
    var openAll: (Workspace) -> Void
    /// The page of a capability, by the ID of its package.
    var openCapability: (_ packageID: String, Workspace) -> Void
    var openConnection: (_ connectionID: UUID, _ packageID: String, Workspace) -> Void
    /// A new connection, which is on only in this workspace.
    var addConnection: (_ packageID: String, Workspace) -> Void
    /// The editor of a skill, a connection or a tool that a person made.
    var editOwn: (ConfigureTab, UUID?) -> Void
    /// The window for what these pages do not cover.
    var manage: () -> Void
    /// What the page of a connection could not save when the person left it for
    /// this one.
    var failure: CapabilityFailure?
    var dismissFailure: () -> Void = {}

    /// A window without those pages: everything opens the one it has.
    static func onlyManage(_ manage: @escaping () -> Void) -> WorkspaceCapabilityRoutes {
        WorkspaceCapabilityRoutes(
            openAll: { _ in manage() }, openCapability: { _, _ in manage() },
            openConnection: { _, _, _ in manage() }, addConnection: { _, _ in manage() },
            editOwn: { _, _ in manage() }, manage: manage
        )
    }
}
