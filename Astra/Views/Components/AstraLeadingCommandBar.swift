import SwiftUI

enum AstraLeadingCommandBarMetrics {
    /// Flush against the traffic lights: no outer inset and no reserved slot —
    /// the cluster's own horizontal padding is the only breathing room. An inert
    /// icon-width spacer used to occupy the first slot on a hunch that clicks
    /// there routed into titlebar chrome, but the toggle bug it accompanied was
    /// actually command delivery + reveal settling (PR #36), and click routing
    /// is owned by `FullScreenSafeHostingView.mouseDownCanMoveWindow` — clicks
    /// on the accessory can never start a window drag, whichever slot is first.
    static let leadingPadding: CGFloat = 0
    static let trailingPadding: CGFloat = 2
    static let expandedTrailingPadding: CGFloat = 10
}

enum AstraLeadingCommandBarLayout {
    private static let leadingCommandClusterWidth = (AstraToolbarCommandMetrics.iconWidth * 2)
        + AstraToolbarCommandMetrics.clusterSpacing
        + (AstraToolbarCommandMetrics.clusterHorizontalPadding * 2)

    /// The collapsed bar ends at the fixed-width workspace icon. Hover changes
    /// only its chrome, so the AppKit accessory and Search never move.
    static let collapsedCommandBarWidth = leadingCommandClusterWidth
        + AstraToolbarCommandMetrics.iconWidth
        + AstraToolbarCommandMetrics.clusterHorizontalPadding
        + AstraLeadingCommandBarMetrics.trailingPadding

    /// Keep enough room for both leading commands and the trailing workspace
    /// icon. This threshold fits the sidebar's minimum supported width, allowing
    /// the spacer to pin the action to the sidebar edge in normal layouts.
    static let minimumExpandedWidth = leadingCommandClusterWidth
        + AstraToolbarCommandMetrics.iconWidth
        + AstraLeadingCommandBarMetrics.expandedTrailingPadding
        + AstraLeadingCommandBarMetrics.trailingPadding

    static func commandBarWidth(
        sidebarWidth: CGFloat,
        accessoryLeadingX: CGFloat,
        isSidebarHidden: Bool
    ) -> CGFloat? {
        if isSidebarHidden {
            return collapsedCommandBarWidth
        }
        guard sidebarWidth.isFinite,
              accessoryLeadingX.isFinite else {
            return nil
        }
        let availableWidth = sidebarWidth - accessoryLeadingX
        guard availableWidth >= minimumExpandedWidth else { return nil }
        return availableWidth
    }
}

/// Sidebar-toggle, search, and workspace commands rendered as a plain view so
/// they can live in an AppKit *titlebar accessory* (see
/// `WindowChromeConfigurator`) pinned right after the traffic lights.
///
/// SwiftUI toolbar placement can't keep these next to the window controls: in a
/// `NavigationSplitView`, `.navigation` items resolve to the *detail* column's
/// leading edge, so they drift to the sidebar/detail boundary whenever the column
/// is open. A leading titlebar accessory is column-agnostic — it sits beside the
/// traffic lights in every layout (column open, collapsed, or compact). The
/// built-in NavigationSplitView toggle is suppressed with
/// `.toolbar(removing: .sidebarToggle)` so this is the only such control.
struct AstraLeadingCommandBar: View {
    @Binding var isSearchActive: Bool
    let sidebarCommands: SidebarTitlebarCommandBridge
    @Binding var isSidebarToggleHovered: Bool
    let isSidebarHidden: Bool
    /// Hidden at zero workspaces, where the main canvas already shows a full
    /// labeled creation CTA (`WorkspaceEmptyStateView`) and this icon would
    /// just duplicate it; shown once at least one workspace exists, its
    /// normal state (see `WorkspaceAvailabilityPresentation`).
    var showsNewWorkspaceCommand: Bool = true
    /// Height of the title bar the hosting accessory occupies, measured at runtime
    /// by `WindowChromeConfigurator`. The bar fills it and centers its content, so
    /// the icons sit on the traffic-light row at *any* title bar height (windowed,
    /// zoomed, or full screen). `nil` before the window is laid out → intrinsic
    /// height; the coordinator re-centers on the next layout pass.
    var titleBarHeight: CGFloat? = nil
    /// Width from the accessory's leading edge to the sidebar's trailing edge.
    var commandBarWidth: CGFloat? = nil

    private var sidebarToggleHelp: String {
        isSidebarHidden ? "Show sidebar" : "Hide sidebar"
    }

    var body: some View {
        HStack(spacing: 0) {
            leadingCommands
            if isSidebarHidden {
                if showsNewWorkspaceCommand {
                    newWorkspaceButton
                        .padding(.trailing, AstraToolbarCommandMetrics.clusterHorizontalPadding)
                }
            } else {
                Spacer(minLength: 0)
                if showsNewWorkspaceCommand {
                    newWorkspaceButton
                        .padding(.trailing, AstraLeadingCommandBarMetrics.expandedTrailingPadding)
                }
            }
        }
        .padding(.leading, AstraLeadingCommandBarMetrics.leadingPadding)
        .padding(.trailing, AstraLeadingCommandBarMetrics.trailingPadding)
        // Fill the measured title bar height and center: the icons land on the
        // traffic-light row by construction, with no fixed pixel offset to drift
        // when the title bar height changes. `nil` height = intrinsic, until the
        // coordinator supplies the measurement.
        .frame(width: commandBarWidth, height: titleBarHeight, alignment: .leading)
        // On macOS 26 the titlebar's backdrop tints this band darker than the
        // sidebar below it. Paint the sidebar's own color so the panel reads as
        // one surface from the traffic lights down.
        .background {
            if !isSidebarHidden {
                Stanford.sidebarBackground
            }
        }
        // The sidebar's trailing hairline across the titlebar band. `SidebarSurface`
        // draws it for the body, but SwiftUI content starts below the titlebar and a
        // line drawn beneath the titlebar's backdrop view is blurred away. This bar
        // sits above that view and ends exactly at the sidebar edge.
        .overlay(alignment: .trailing) {
            if !isSidebarHidden {
                Rectangle()
                    .fill(Stanford.separator)
                    .frame(width: 1)
            }
        }
    }

    private var leadingCommands: some View {
        AstraToolbarCommandCluster {
            Button {
                sidebarCommands.requestSidebarToggle()
            } label: {
                AstraToolbarCommandIcon(systemImage: "sidebar.left", isActive: false)
            }
            .buttonStyle(.plain)
            .help(sidebarToggleHelp)
            .onHover { isSidebarToggleHovered = $0 }
            .onDisappear { isSidebarToggleHovered = false }
            .accessibilityIdentifier("SidebarToggleButton")
            .accessibilityLabel(sidebarToggleHelp)

            Button { isSearchActive.toggle() } label: {
                AstraToolbarCommandIcon(systemImage: "magnifyingglass", isActive: isSearchActive)
            }
            .buttonStyle(.plain)
            .help("Search (⌘F)")
            // ⌘F is owned by ContentView (`searchHotkey`): this bar is hosted in an
            // AppKit titlebar accessory, outside the window's key responder chain,
            // so a `.keyboardShortcut` here would never fire.
            .accessibilityLabel("Search")
        }
    }

    private var newWorkspaceButton: some View {
        NewWorkspaceCommandButton {
            sidebarCommands.requestNewWorkspace()
        }
    }
}
