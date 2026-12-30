import SwiftUI

/// The detail column with workspace navigation: the row at the top of the
/// window, and everything else under it.
struct WorkspaceShellDetail<Header: View & Equatable, Trailing: View, Content: View>: View {
    let header: Header
    /// The buttons at the end of the row.
    let trailing: Trailing
    /// The row ends where the shelf starts, which has its tabs on the same line.
    var headerTrailingInset: CGFloat = 0
    @ViewBuilder let content: () -> Content

    var body: some View {
        content()
            .padding(.top, WorkspacePageLayout.headerHeight)
            .overlayPreferenceValue(WorkspaceShellTaskControls.Key.self, alignment: .top) { controls in
                header
                    .equatable()
                    .environment(\.workspaceShellSlots, WorkspaceShellSlots(
                        taskControls: controls?.view, trailing: AnyView(trailing)
                    ))
                    .padding(.trailing, headerTrailingInset)
            }
            .ignoresSafeArea(.container, edges: .top)
    }
}

/// What the row shows and does not own. It goes through the environment, so a
/// change reaches the slots and does not build the row again.
struct WorkspaceShellSlots {
    var taskControls: AnyView?
    var trailing: AnyView?
}

private struct WorkspaceShellSlotsKey: EnvironmentKey {
    static var defaultValue: WorkspaceShellSlots { WorkspaceShellSlots() }
}

private struct UsesWorkspaceShellKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var workspaceShellSlots: WorkspaceShellSlots {
        get { self[WorkspaceShellSlotsKey.self] }
        set { self[WorkspaceShellSlotsKey.self] = newValue }
    }

    /// True in a window with workspace navigation. The open task then sends its
    /// controls to the row and makes no toolbar.
    var usesWorkspaceShell: Bool {
        get { self[UsesWorkspaceShellKey.self] }
        set { self[UsesWorkspaceShellKey.self] = newValue }
    }
}

struct WorkspaceShellTaskControlsSlot: View {
    @Environment(\.workspaceShellSlots) private var slots
    @Environment(\.workspaceShellTaskMenu) private var menu

    var body: some View {
        if let controls = slots.taskControls {
            controls
        } else if menu?.isForConversation == true {
            WorkspaceShellTaskMenuButton()
        }
    }
}

struct WorkspaceShellTrailingSlot: View {
    @Environment(\.workspaceShellSlots) private var slots

    var body: some View {
        if let trailing = slots.trailing { trailing }
    }
}
