import SwiftUI

/// Opens the page with the tasks of every workspace, and says how many need the
/// person, run, or have a new result.
struct WorkspaceBarAllTasksRow: View {
    static let title = "All tasks"

    /// The counts of all workspaces.
    let activity: WorkspaceBarActivity
    let isSelected: Bool
    var isNarrow = false
    let action: () -> Void

    @Environment(\.workspaceBarContentScheme) private var contentScheme
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            label.contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Self.title)
        .accessibilityValue(activity.summary)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityIdentifier("WorkspaceBarAllTasks")
        .environment(\.colorScheme, isSelected ? contentScheme : .dark)
        .background { WorkspaceBarRowBackground(isSelected: isSelected, isHovered: isHovered) }
        .padding(.leading, WorkspaceBarLayout.leadingInset)
        .onHover { isHovered = $0 }
        .help(WorkspaceBarText.tooltip(name: Self.title, path: "", activity: activity))
    }

    /// What the row draws. A task that waits for its turn asks for nothing, and
    /// a fourth number does not fit in a bar of the usual width. The tooltip
    /// and VoiceOver say it.
    static func shown(_ activity: WorkspaceBarActivity) -> WorkspaceBarActivity {
        var shown = activity
        shown.live.waiting = 0
        return shown
    }

    @ViewBuilder
    private var label: some View {
        if isNarrow {
            WorkspaceBarIcon(symbolName: "tray.full")
                .overlay(alignment: .topTrailing) {
                    WorkspaceBarTileMark(activity: Self.shown(activity), isSelected: isSelected)
                        .offset(x: 7, y: -4)
                }
                // The row starts after the inset, so this centers the icon in the bar.
                .padding(.trailing, WorkspaceBarLayout.leadingInset)
                .frame(maxWidth: .infinity)
                .frame(height: WorkspaceBarLayout.narrowIconRowHeight)
        } else {
            HStack(spacing: 10) {
                Image(systemName: "tray.full")
                    .font(Stanford.ui(13, weight: .medium))
                    .frame(width: 22)
                Text(Self.title)
                    .font(Stanford.ui(15, weight: isSelected ? .bold : .medium))
                    .lineLimit(1)
                Spacer(minLength: 4)
                WorkspaceBarSignals(activity: Self.shown(activity), countsNewResults: true)
            }
            .foregroundStyle(Stanford.workspaceFrameText)
            .padding(.leading, WorkspaceBarLayout.rowLeadingPadding)
            .padding(.trailing, WorkspaceBarLayout.rowTrailingPadding)
            .frame(height: Stanford.sidebarWorkspaceRowHeight)
        }
    }
}
