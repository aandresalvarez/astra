import SwiftUI

/// The pages of a workspace, in the order the header shows them.
enum WorkspaceSection: String, CaseIterable, Identifiable, Sendable {
    case overview
    case tasks
    case apps
    /// The folders of the workspace with their files, and its servers.
    case files
    case context
    case capabilities
    case routines

    var id: String { rawValue }

    var title: String {
        switch self {
        case .overview: "Overview"
        case .tasks: "Tasks"
        case .apps: "Apps"
        case .files: "Files"
        case .context: "Context"
        case .capabilities: "Capabilities"
        case .routines: "Routines"
        }
    }

    var symbolName: String {
        switch self {
        case .overview: "house"
        case .tasks: "rectangle.split.3x1"
        case .apps: "square.grid.2x2"
        case .files: "folder"
        case .context: "text.alignleft"
        case .capabilities: "puzzlepiece.extension"
        case .routines: "arrow.triangle.2.circlepath"
        }
    }

    /// The pages that hold the new-task composer.
    var hasComposer: Bool { self == .overview || self == .tasks }

    /// Apps shows only in a workspace that has one: an empty optional feature
    /// must not read as unfinished setup. It also shows while its page is open,
    /// which the menu under the name of the workspace can do without an app.
    static func visible(hasApps: Bool, selected: WorkspaceSection? = nil) -> [WorkspaceSection] {
        allCases.filter { $0 != .apps || hasApps || selected == .apps }
    }
}

/// Measures every workspace page shares.
enum WorkspacePageLayout {
    static let columnWidth: CGFloat = 880
    static let horizontalPadding: CGFloat = 32
    static let verticalPadding: CGFloat = 28
    static let blockSpacing: CGFloat = 24
    static let headerHeight: CGFloat = 52
    static let rowHeight: CGFloat = 44
    static let rowHeightWithDetail: CGFloat = 56
}
