import SwiftUI
import ASTRAModels

/// One workspace in the bar. The whole row is one button that opens it;
/// nothing expands, and nothing waits for the pointer. An archived workspace is
/// quiet until it is the selected one.
struct WorkspaceBarRow: View {
    let workspace: Workspace
    let activity: WorkspaceBarActivity
    let isSelected: Bool
    var isNarrow = false
    var isFocused = false
    /// Set while the order is manual.
    var reorder: WorkspaceBarReorder?
    let actions: WorkspaceBarActions

    @Environment(\.workspaceBarContentScheme) private var contentScheme
    @State private var isHovered = false

    var body: some View {
        // A deleted one can be drawn once more before the list leaves it out.
        if workspace.isLive { row }
    }

    private var row: some View {
        Button { actions.open(workspace) } label: {
            label
                .contentShape(Rectangle())
                .workspaceBarDragSource(workspace, reorder: reorder)
        }
        .buttonStyle(.plain)
        .opacity(workspace.isArchived && !isSelected ? Self.archivedOpacity : 1)
        .accessibilityLabel(workspace.name)
        .accessibilityValue(workspace.isArchived ? "Archived" : activity.summary)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .overlay(alignment: .trailing) {
            if !buttons.isEmpty {
                HStack(spacing: 0) {
                    if buttons.contains(.newTask) {
                        WorkspaceBarNewTaskButton(workspace: workspace, actions: actions)
                    }
                    WorkspaceBarOptionsButton(workspace: workspace, actions: actions)
                }
                .padding(.trailing, Self.buttonsTrailingPadding)
            }
        }
        .environment(\.colorScheme, isSelected ? contentScheme : .dark)
        .background {
            WorkspaceBarRowBackground(isSelected: isSelected, isHovered: isHovered, isFocused: isFocused)
        }
        .padding(.leading, WorkspaceBarLayout.leadingInset)
        .onHover { isHovered = $0 }
        .help(WorkspaceBarText.tooltip(
            name: workspace.name,
            path: (workspace.primaryPath as NSString).abbreviatingWithTildeInPath,
            activity: activity
        ))
        .appContextMenu { WorkspaceBarOptionsMenu(workspace: workspace, actions: actions) }
        .workspaceBarDropTarget(workspace, reorder: reorder, move: actions.move)
    }

    enum RowButton: Equatable { case newTask, options }

    /// The narrow bar has no room for them; the context menu has both. Nothing
    /// starts in an archived workspace.
    static func buttons(isSelected: Bool, isNarrow: Bool, isArchived: Bool) -> [RowButton] {
        guard isSelected, !isNarrow else { return [] }
        return isArchived ? [.options] : [.newTask, .options]
    }

    private var buttons: [RowButton] {
        Self.buttons(isSelected: isSelected, isNarrow: isNarrow, isArchived: workspace.isArchived)
    }

    private static let buttonsTrailingPadding: CGFloat = 8
    static let archivedOpacity: Double = 0.75

    @ViewBuilder
    private var label: some View {
        if isNarrow {
            WorkspaceTile(workspace: workspace, size: WorkspaceBarLayout.narrowTileSize)
                .overlay(alignment: .topTrailing) {
                    WorkspaceBarTileMark(activity: activity, isSelected: isSelected)
                        .offset(x: 8, y: -7)
                }
                // The row starts after the inset, so this centers the tile in the bar.
                .padding(.trailing, WorkspaceBarLayout.leadingInset)
                .frame(maxWidth: .infinity)
                .frame(height: WorkspaceBarLayout.narrowRowHeight)
        } else {
            HStack(spacing: 10) {
                WorkspaceTile(workspace: workspace)
                Text(workspace.name)
                    .font(Stanford.ui(15, weight: isSelected ? .bold : .medium))
                    .foregroundStyle(Stanford.workspaceFrameText)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 4)
                WorkspaceBarSignals(activity: activity)
            }
            .padding(.leading, WorkspaceBarLayout.rowLeadingPadding)
            .padding(.trailing, buttons.isEmpty
                ? WorkspaceBarLayout.rowTrailingPadding
                : CGFloat(buttons.count) * WorkspaceBarRowIcon.width + Self.buttonsTrailingPadding + 4)
            .frame(height: Stanford.sidebarWorkspaceRowHeight)
        }
    }
}

/// The counts at the end of a row. The words are on the row itself.
struct WorkspaceBarSignals: View {
    let activity: WorkspaceBarActivity
    /// A workspace only says that it has new results. All tasks says how many.
    var countsNewResults = false

    var body: some View {
        if !activity.isEmpty {
            HStack(spacing: 8) {
                if activity.needsYou > 0 { WorkspaceBarNeedsYouBadge(count: activity.needsYou) }
                if activity.live.running > 0 {
                    count(activity.live.running, symbolName: "circle.dotted", tint: Stanford.running)
                }
                if activity.live.waiting > 0 {
                    count(activity.live.waiting, symbolName: "clock", tint: Stanford.workspaceFrameSecondaryText)
                }
                if activity.unread > 0 {
                    HStack(spacing: 4) {
                        NewResultDot(size: 9, tint: Stanford.workspaceFrameNewResult)
                        if countsNewResults { number(activity.unread) }
                    }
                }
            }
            .fixedSize()
            .accessibilityHidden(true)
        }
    }

    private func count(_ count: Int, symbolName: String, tint: Color) -> some View {
        HStack(spacing: 3) {
            Image(systemName: symbolName).foregroundStyle(tint)
            number(count)
        }
        .font(Stanford.ui(12, weight: .semibold))
    }

    private func number(_ count: Int) -> some View {
        Text("\(count)")
            .font(Stanford.ui(12, weight: .semibold))
            .foregroundStyle(Stanford.workspaceFrameText)
            .monospacedDigit()
    }
}

/// How many tasks wait for the person: the one loud mark of the bar.
struct WorkspaceBarNeedsYouBadge: View {
    let count: Int

    var body: some View {
        Text("\(count)")
            .font(Stanford.ui(11, weight: .bold))
            .monospacedDigit()
            .foregroundStyle(Color.black.opacity(0.85))
            .padding(.horizontal, 5)
            .frame(minWidth: 17, minHeight: 17)
            .background(Stanford.workspaceFrameAttention, in: Capsule())
    }
}

/// The one mark a tile has room for: the most urgent thing in the workspace.
struct WorkspaceBarTileMark: View {
    enum Kind: Equatable {
        case needsYou, running, waiting, unread

        init?(_ activity: WorkspaceBarActivity) {
            if activity.needsYou > 0 { self = .needsYou }
            else if activity.live.running > 0 { self = .running }
            else if activity.live.waiting > 0 { self = .waiting }
            else if activity.unread > 0 { self = .unread }
            else { return nil }
        }
    }

    let activity: WorkspaceBarActivity
    let isSelected: Bool

    var body: some View {
        if let kind = Kind(activity) {
            mark(kind)
                .frame(width: 17, height: 17)
                // Cuts the mark out of the tile with the color behind both.
                .background(Circle().fill(isSelected ? Stanford.workspaceContent : Stanford.workspaceBarBackground))
                .accessibilityHidden(true)
        }
    }

    @ViewBuilder
    private func mark(_ kind: Kind) -> some View {
        switch kind {
        case .needsYou: symbol("person.crop.circle.fill", tint: Stanford.pendingUser)
        case .running: symbol("circle.dotted", tint: Stanford.running)
        case .waiting: symbol("clock.fill", tint: Stanford.workspaceFrameSecondaryText)
        case .unread: NewResultDot(size: 9, tint: Stanford.workspaceFrameNewResult)
        }
    }

    private func symbol(_ name: String, tint: Color) -> some View {
        Image(systemName: name).font(Stanford.ui(13, weight: .bold)).foregroundStyle(tint)
    }
}
