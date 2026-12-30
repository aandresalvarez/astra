import SwiftUI

/// The widths of the sidebar column in one of its states.
struct SidebarColumnWidths: Equatable {
    let minimum: CGFloat
    let ideal: CGFloat
    let maximum: CGFloat

    static let taskSidebar = SidebarColumnWidths(
        minimum: SidebarColumnLayout.expandedMinimumWidth,
        ideal: SidebarColumnLayout.expandedIdealWidth,
        maximum: SidebarColumnLayout.expandedMaximumWidth
    )
    static let wideBar = SidebarColumnWidths(minimum: 240, ideal: 272, maximum: 340)
    static let narrowBar = SidebarColumnWidths(
        minimum: WorkspaceBarLayout.narrowWidth,
        ideal: WorkspaceBarLayout.narrowWidth,
        maximum: WorkspaceBarLayout.narrowWidth
    )

    /// Nil, or a width nobody can use, gives the ideal one.
    func clamped(_ width: CGFloat?) -> CGFloat {
        guard let width, width.isFinite else { return ideal }
        return min(max(width, minimum), maximum)
    }
}

/// One wish for a width. Two wishes for the same width are not the same wish.
struct SidebarColumnWidthRequest: Equatable {
    let id: Int
    let width: CGFloat
}

/// The left column with workspace navigation: the band with the traffic lights,
/// and the workspace bar under it. The band moves the window. It holds the
/// button that hides the names; a narrow bar has no room beside the lights and
/// shows its own button below them.
struct WorkspaceShellSidebar<Bar: View>: View {
    let isNarrow: Bool
    let onHideNames: () -> Void
    @ViewBuilder let bar: () -> Bar

    @State private var isFullScreen = false

    var body: some View {
        VStack(spacing: 0) {
            titleBand
            bar()
        }
        .background(Stanford.workspaceBarBackground, ignoresSafeAreaEdges: .all)
        .ignoresSafeArea(.container, edges: .top)
        .background { WorkspaceShellFullScreenReader(isFullScreen: $isFullScreen).frame(width: 0, height: 0) }
    }

    private var titleBand: some View {
        HStack(spacing: 0) {
            if !isNarrow {
                WorkspaceBarIconButton(symbolName: "sidebar.left", title: "Hide names", action: onHideNames)
                    .accessibilityIdentifier("SidebarToggleButton")
            }
            Spacer(minLength: 0)
        }
        .padding(.leading, WorkspaceShellLayout.titleBandLeadingInset(isFullScreen: isFullScreen))
        .frame(height: WorkspaceShellLayout.titleBandHeight)
        .background { WorkspaceShellDragArea() }
        // The bar is dark in both modes, and this button stands on its color.
        .environment(\.colorScheme, .dark)
    }
}
