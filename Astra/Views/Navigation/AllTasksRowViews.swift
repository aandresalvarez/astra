import SwiftUI
import ASTRACore
import ASTRAModels

/// What a row has room for. The line that says why a task waits goes first,
/// and then the name of the workspace gets shorter.
struct AllTasksLayout: Equatable {
    let showsReason: Bool
    let workspaceWidth: CGFloat

    init(pageWidth: CGFloat) {
        showsReason = pageWidth >= 860
        workspaceWidth = pageWidth >= 760 ? 170 : pageWidth >= 600 ? 130 : 96
    }
}

/// The task's name with the reason beside it. A long name takes no more than
/// its share: in the first group the reason is what the person has to read.
struct AllTasksTitleLayout: Layout {
    static let spacing: CGFloat = 16
    private static let reasonShare: CGFloat = 0.45

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let sizes = subviews.map { $0.sizeThatFits(.unspecified) }
        let full = sizes.map(\.width).reduce(0, +) + Self.spacing * CGFloat(max(0, sizes.count - 1))
        return CGSize(
            width: min(full, max(0, proposal.width ?? full)),
            height: sizes.map(\.height).max() ?? 0
        )
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let title = subviews.first else { return }
        let reason = subviews.dropFirst().first
        let widths = Self.widths(
            available: bounds.width,
            title: title.sizeThatFits(.unspecified).width,
            reason: reason?.sizeThatFits(.unspecified).width
        )
        title.place(
            at: CGPoint(x: bounds.minX, y: bounds.midY), anchor: .leading,
            proposal: ProposedViewSize(width: widths.title, height: bounds.height)
        )
        reason?.place(
            at: CGPoint(x: bounds.minX + widths.title + Self.spacing, y: bounds.midY), anchor: .leading,
            proposal: ProposedViewSize(width: widths.reason, height: bounds.height)
        )
    }

    static func widths(available: CGFloat, title: CGFloat, reason: CGFloat?) -> (title: CGFloat, reason: CGFloat) {
        guard let reason else { return (min(title, available), 0) }
        let room = max(0, available - spacing)
        let kept = min(reason, room * reasonShare)
        let titleWidth = min(title, room - kept)
        return (titleWidth, min(reason, room - titleWidth))
    }
}

/// What a row can do. The page finds the task again: a row is only a value.
@MainActor
struct AllTasksRowActions {
    let open: () -> Void
    let togglePin: () -> Void
    let openWorkspace: () -> Void
    /// For the menu, which reads the task when it opens.
    let task: () -> AgentTask?
    let rename: (AgentTask) -> Void
    let askToDelete: (AgentTask) -> Void
}

/// As on the board: it asks first, and the agent owns a task that runs.
private struct AllTasksDeleteItem: View {
    let task: () -> AgentTask?
    let askToDelete: (AgentTask) -> Void
    @Environment(\.workspaceListTaskMenu) private var menu

    var body: some View {
        if let task = task(), menu?.menu(for: task, rename: {}) != nil {
            Divider()
            Button("Delete task…", systemImage: "trash", role: .destructive) { askToDelete(task) }
                .disabled(task.status == .running)
        }
    }
}

/// State, name, why it waits for the person, workspace, time and pin. It is
/// compared by what it shows, so a change on the page draws only the rows that
/// changed.
struct AllTasksRowView: View, Equatable {
    let row: AllTasksRow
    var reason: String?
    let layout: AllTasksLayout
    /// The day "Yesterday" is counted from.
    let day: Date
    let isFirst: Bool
    let isLast: Bool
    /// The arrow keys are here.
    var isFocused = false
    let actions: AllTasksRowActions

    @State private var isHovered = false

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.row == rhs.row && lhs.reason == rhs.reason && lhs.layout == rhs.layout && lhs.day == rhs.day
            && lhs.isFirst == rhs.isFirst && lhs.isLast == rhs.isLast && lhs.isFocused == rhs.isFocused
    }

    private static let cardPadding: CGFloat = 16
    /// How far the mark under the pointer goes past the text.
    private static let highlightInset: CGFloat = 6
    private static let symbolWidth: CGFloat = 18
    private static let symbolSpacing: CGFloat = 12

    var body: some View {
        HStack(spacing: 4) {
            Button(action: actions.open) {
                label.contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(tooltip)
            .accessibilityLabel(row.title)
            .accessibilityValue(accessibilityValue)
            TaskPinButton(isPinned: row.isPinned, isRowHovered: isHovered, toggle: actions.togglePin)
        }
        .padding(.leading, Self.cardPadding - Self.highlightInset)
        .padding(.trailing, Self.cardPadding - Self.highlightInset - 4)
        .frame(height: WorkspacePageLayout.rowHeight)
        .background { highlight }
        .padding(.horizontal, Self.highlightInset)
        .overlay(alignment: .top) {
            if !isFirst {
                Rectangle()
                    .fill(Stanford.separator)
                    .frame(height: 1)
                    .padding(.leading, Self.cardPadding + Self.symbolWidth + Self.symbolSpacing)
                    .padding(.trailing, Self.cardPadding)
            }
        }
        .background { AllTasksCardPart(isFirst: isFirst, isLast: isLast) }
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
        .appContextMenu { menu }
    }

    @ViewBuilder
    private var highlight: some View {
        let shape = RoundedRectangle(cornerRadius: Stanford.radiusMedium, style: .continuous)
        ZStack {
            if isHovered { shape.fill(Color.primary.opacity(0.04)) }
            if isFocused { shape.strokeBorder(Stanford.focusRing, lineWidth: Stanford.strokeFocusWidth) }
        }
        .padding(.vertical, 1)
    }

    private var label: some View {
        HStack(spacing: Self.symbolSpacing) {
            mark.frame(width: Self.symbolWidth)
            AllTasksTitleLayout {
                Text(row.title)
                    .font(Stanford.ui(15, weight: isEmphasized ? .semibold : .regular))
                    .foregroundStyle(Stanford.black)
                    .lineLimit(1)
                    .truncationMode(.tail)
                if layout.showsReason, let reason {
                    Text(reason)
                        .font(Stanford.ui(13))
                        .foregroundStyle(Stanford.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            Spacer(minLength: 0)
            workspaceLabel
                .frame(width: layout.workspaceWidth, alignment: .leading)
            Text(time)
                .font(Stanford.ui(13))
                .monospacedDigit()
                .foregroundStyle(Stanford.textSecondary)
                .lineLimit(1)
                .fixedSize()
                .frame(minWidth: 82, alignment: .trailing)
        }
        .frame(maxHeight: .infinity)
    }

    @ViewBuilder
    private var mark: some View {
        let state = state
        // The group already says that it is new. That the run failed must not
        // wait until the task is open.
        if isNewResult, row.status != .failed {
            NewResultDot()
        } else {
            Image(systemName: state.symbolName)
                .font(Stanford.ui(14))
                .foregroundStyle(color(of: state))
        }
    }

    @ViewBuilder
    private var workspaceLabel: some View {
        if let workspace = row.workspace {
            HStack(spacing: 8) {
                WorkspaceTile(look: workspace.tile, size: 20)
                Text(workspace.name)
                    .font(Stanford.ui(13))
                    .foregroundStyle(Stanford.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        } else {
            // Without a name the times still stand in one column.
            Color.clear.frame(height: 1)
        }
    }

    @ViewBuilder
    private var menu: some View {
        Button("Open task", systemImage: "arrow.right.circle", action: actions.open)
        Button(
            row.isPinned ? "Unpin" : "Pin",
            systemImage: row.isPinned ? "pin.slash" : "pin", action: actions.togglePin
        )
        if let workspace = row.workspace {
            Button("Open \(workspace.name)", systemImage: "rectangle.split.3x1", action: actions.openWorkspace)
        }
        WorkspaceListTaskMenuItems(task: actions.task, leavingOut: [.pin, .unpin], rename: actions.rename)
        AllTasksDeleteItem(task: actions.task, askToDelete: actions.askToDelete)
    }

    // MARK: What it says

    private var isNewResult: Bool { row.group == .newResults }
    private var isEmphasized: Bool { isNewResult || row.group == .needsYou }

    private var state: WorkspaceHeaderTaskState {
        row.liveState ?? .resolve(status: row.status, isDone: row.isDone, stop: row.stop)
    }

    /// Color is for what is different. A task that finished well or waits for
    /// its turn is neither, and most rows are one of those.
    private func color(of state: WorkspaceHeaderTaskState) -> Color {
        if row.group == .queued || (row.liveState == nil && row.status == .completed) { return Stanford.textSecondary }
        return state.color
    }

    private var time: String { TaskLastActivity.listLabel(for: row.date, now: day) }

    private var tooltip: String {
        var lines = [row.title, "\(state.detail) · \(Formatters.fullDate(row.date))"]
        if let reason, reason != state.detail { lines.insert(reason, at: 1) }
        return lines.joined(separator: "\n")
    }

    private var accessibilityValue: String {
        [
            isNewResult ? "New result" : nil,
            state.detail,
            reason == state.detail ? nil : reason,
            row.workspace?.name,
            row.isPinned ? "Pinned" : nil,
            time
        ]
        .compactMap { $0 }
        .joined(separator: ", ")
    }
}

/// The part of the card behind one row. The rows are lazy, so no view holds all
/// of them and could draw one card around the group. Each draws the whole
/// shape, longer than itself where the card goes on, and cuts it at its edge.
struct AllTasksCardPart: View {
    let isFirst: Bool
    let isLast: Bool

    private static let overlap = Stanford.radiusLarge * 2

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Stanford.radiusLarge, style: .continuous)
        shape
            .fill(Stanford.cardBackground)
            .overlay { shape.strokeBorder(Stanford.workspaceBorder) }
            .padding(.top, isFirst ? 0 : -Self.overlap)
            .padding(.bottom, isLast ? 0 : -Self.overlap)
            .clipped()
            // Clipping cuts the drawing only. The part past the edge would
            // still take the clicks of the row above.
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

/// The title of a group and how many tasks it has. "Older" opens and closes.
struct AllTasksGroupTitle: View {
    let group: AllTasksGroup
    let count: Int
    /// Nil for a group that cannot be closed.
    let isOpen: Bool?
    let toggle: () -> Void

    var body: some View {
        Group {
            if let isOpen {
                Button(action: toggle) {
                    HStack(spacing: 7) {
                        Image(systemName: "chevron.right")
                            .font(Stanford.ui(10, weight: .semibold))
                            .foregroundStyle(Stanford.textSecondary)
                            .rotationEffect(.degrees(isOpen ? 90 : 0))
                            .frame(width: 12)
                        words
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(isOpen ? "Hide the older tasks" : "Show the older tasks")
                .accessibilityLabel(group.title)
                .accessibilityValue("\(isOpen ? "Open" : "Closed"), \(tasks)")
            } else {
                words
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("\(group.title), \(tasks)")
            }
        }
        .accessibilityAddTraits(.isHeader)
        .padding(.top, 24)
        .padding(.bottom, 10)
    }

    private var tasks: String { count == 1 ? "1 task" : "\(count) tasks" }

    private var words: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(group.title)
                .font(Stanford.ui(14, weight: .semibold))
                .foregroundStyle(Stanford.black)
            Text("\(count)")
                .font(Stanford.ui(13))
                .monospacedDigit()
                .foregroundStyle(Stanford.textSecondary)
        }
    }
}
