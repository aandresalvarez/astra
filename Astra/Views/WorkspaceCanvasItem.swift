import Foundation

/// What the shelf can show. The pages of its tabs are `WorkspaceShelfTab`.
enum WorkspaceCanvasItem: String, Equatable {
    case plan
    case markdown
    case browser
    case query
    /// The live app preview shown while building an app by chatting in App Studio.
    case appPreview
}
