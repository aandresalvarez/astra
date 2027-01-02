import SwiftUI

/// The line above the composer.
struct WorkspaceOverviewHeading: View {
    let prompt: String

    var body: some View {
        WorkspacePageHeader(title: prompt) { EmptyView() }
            .frame(maxWidth: WorkspacePageLayout.columnWidth, alignment: .leading)
            .padding(.horizontal, WorkspacePageLayout.horizontalPadding)
            .padding(.top, WorkspacePageLayout.verticalPadding)
            .padding(.bottom, WorkspacePageLayout.blockSpacing - WorkspaceComposerLayout.composerVerticalInset)
            .frame(maxWidth: .infinity)
    }
}

/// What the Overview shows under the composer: the cards, then the latest tasks
/// if there are any. Only this part scrolls, so the composer is always there.
///
/// In an archived workspace there is no composer above it, and the tasks come
/// first: they are what the person comes back to read.
struct WorkspaceOverviewBody: View {
    let cards: [WorkspaceOverviewCard]
    let latest: WorkspaceOverviewLatestTasks
    let onOpenSection: (WorkspaceSection) -> Void
    let onOpenTask: (UUID) -> Void
    var onUseMainFolder: () -> Void = {}
    @Environment(\.isWorkspaceArchived) private var isArchived

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: WorkspacePageLayout.blockSpacing) {
                if isArchived {
                    latestTasks(WorkspaceArchiveWords.overviewTasks)
                    cardGrid
                } else {
                    cardGrid
                    latestTasks("Latest tasks")
                }
            }
            .frame(maxWidth: WorkspacePageLayout.columnWidth, alignment: .leading)
            .padding(.horizontal, WorkspacePageLayout.horizontalPadding)
            .padding(.top, isArchived
                ? WorkspacePageLayout.verticalPadding
                : WorkspacePageLayout.blockSpacing - WorkspaceComposerLayout.composerVerticalInset)
            .padding(.bottom, WorkspacePageLayout.verticalPadding)
            .frame(maxWidth: .infinity)
        }
        .scrollBounceBehavior(.basedOnSize)
    }

    private var cardGrid: some View {
        WorkspaceOverviewCardGrid {
            ForEach(cards) { card in
                WorkspaceOverviewCardView(
                    card: card, onOpen: { onOpenSection(card.section) }, onUseMainFolder: onUseMainFolder
                )
            }
        }
    }

    @ViewBuilder
    private func latestTasks(_ title: String) -> some View {
        if !latest.rows.isEmpty {
            WorkspaceOverviewLatestTasksView(
                title: title,
                latest: latest,
                onOpenTask: onOpenTask,
                onSeeAll: { onOpenSection(.tasks) }
            )
        } else if isArchived {
            Text(WorkspaceArchiveWords.noTasks)
                .font(Stanford.ui(15))
                .foregroundStyle(Stanford.textSecondary)
        }
    }
}

// MARK: - Cards

struct WorkspaceOverviewCardView: View {
    let card: WorkspaceOverviewCard
    let onOpen: () -> Void
    var onUseMainFolder: () -> Void = {}

    @State private var isHovered = false

    /// A list keeps one line per name; a text wraps.
    private var isList: Bool {
        !card.isInvitation && (card.section == .files || card.section == .apps)
    }

    var body: some View {
        Button(action: onOpen) {
            WorkspacePageCard {
                VStack(alignment: .leading, spacing: 8) {
                    title
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(Array(card.lines.enumerated()), id: \.offset) { _, line in
                            Text(line)
                                .font(Stanford.ui(14))
                                .foregroundStyle(card.isInvitation ? Stanford.textSecondary : Stanford.black)
                                .lineLimit(isList ? 1 : 4)
                                .truncationMode(isList ? .middle : .tail)
                                .multilineTextAlignment(.leading)
                        }
                    }
                    if let folder = card.newTaskFolder {
                        Spacer(minLength: 0)
                        WorkspaceNewTaskFolderText(folder: folder)
                        // The place of the button that lies over the card: one
                        // inside the label of another gets no clicks.
                        useMainFolder.hidden()
                    }
                }
                .padding(.vertical, 14)
                .frame(minHeight: 92, maxHeight: .infinity, alignment: .top)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(card.title), \(card.verb)")
        .accessibilityValue((card.lines + [card.newTaskFolder?.text].compactMap { $0 }).joined(separator: ", "))
        .overlay(alignment: .bottomLeading) {
            if card.newTaskFolder != nil {
                useMainFolder.padding(.horizontal, 16).padding(.vertical, 14)
            }
        }
        .overlay {
            RoundedRectangle(cornerRadius: Stanford.radiusLarge, style: .continuous)
                .strokeBorder(Stanford.workspaceAccent.opacity(isHovered ? Stanford.strokeActive : 0))
                .allowsHitTesting(false)
        }
        .onHover { isHovered = $0 }
    }

    private var useMainFolder: some View {
        WorkspacePageVerb(WorkspaceNewTaskFolder.useMainTitle, action: onUseMainFolder)
    }

    private var title: some View {
        HStack(spacing: 8) {
            Image(systemName: card.section.symbolName)
                .font(Stanford.ui(14))
                .foregroundStyle(Stanford.textSecondary)
                .frame(width: 20)
            Text(card.title)
                .font(Stanford.ui(15, weight: .semibold))
                .foregroundStyle(Stanford.black)
                .layoutPriority(1)
            Spacer(minLength: 0)
            Text(card.verb)
                .font(Stanford.ui(13, weight: .semibold))
                .foregroundStyle(Stanford.workspaceAccent)
        }
        .lineLimit(1)
    }
}

/// Cards of one height in a row, or one under the other when they do not fit.
/// A layout and not a measured width in view state: nothing here can feed back
/// into itself.
struct WorkspaceOverviewCardGrid: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = resolvedWidth(proposal)
        let heights = rowHeights(width: width, subviews: subviews)
        let gaps = CGFloat(max(0, heights.count - 1)) * WorkspaceOverviewCardColumns.spacing
        return CGSize(width: width, height: heights.reduce(0, +) + gaps)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let columns = WorkspaceOverviewCardColumns.count(cards: subviews.count, width: bounds.width)
        let width = cardWidth(columns: columns, in: bounds.width)
        var y = bounds.minY
        for (row, height) in rowHeights(width: bounds.width, subviews: subviews).enumerated() {
            for column in 0..<columns where row * columns + column < subviews.count {
                subviews[row * columns + column].place(
                    at: CGPoint(
                        x: bounds.minX + CGFloat(column) * (width + WorkspaceOverviewCardColumns.spacing),
                        y: y
                    ),
                    proposal: ProposedViewSize(width: width, height: height)
                )
            }
            y += height + WorkspaceOverviewCardColumns.spacing
        }
    }

    private func resolvedWidth(_ proposal: ProposedViewSize) -> CGFloat {
        guard let width = proposal.width, width.isFinite else { return WorkspacePageLayout.columnWidth }
        return width
    }

    private func cardWidth(columns: Int, in width: CGFloat) -> CGFloat {
        max(0, (width - CGFloat(columns - 1) * WorkspaceOverviewCardColumns.spacing) / CGFloat(columns))
    }

    private func rowHeights(width: CGFloat, subviews: Subviews) -> [CGFloat] {
        let columns = WorkspaceOverviewCardColumns.count(cards: subviews.count, width: width)
        let proposal = ProposedViewSize(width: cardWidth(columns: columns, in: width), height: nil)
        return stride(from: 0, to: subviews.count, by: columns).map { start in
            subviews[start..<min(start + columns, subviews.count)]
                .map { $0.sizeThatFits(proposal).height }
                .max() ?? 0
        }
    }
}

// MARK: - Latest tasks

struct WorkspaceOverviewLatestTasksView: View {
    var title = "Latest tasks"
    let latest: WorkspaceOverviewLatestTasks
    let onOpenTask: (UUID) -> Void
    let onSeeAll: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text(title)
                    .font(Stanford.ui(15, weight: .semibold))
                    .foregroundStyle(Stanford.black)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 16)
                if let seeAll = latest.seeAllTitle {
                    WorkspacePageVerb(seeAll, action: onSeeAll)
                }
            }
            WorkspacePageCard {
                ForEach(latest.rows) { row in
                    if row.id != latest.rows.first?.id { Divider() }
                    WorkspaceOverviewTaskRowView(row: row) { onOpenTask(row.id) }
                }
            }
        }
    }
}

struct WorkspaceOverviewTaskRowView: View {
    let row: WorkspaceOverviewTaskRow
    let onOpen: () -> Void

    var body: some View {
        Button(action: onOpen) {
            HStack(spacing: 10) {
                Text(row.title)
                    .font(Stanford.ui(15, weight: row.isUnread ? .semibold : .regular))
                    .foregroundStyle(Stanford.black)
                    .lineLimit(1)
                    .help(row.title)
                Spacer(minLength: 12)
                if row.isUnread {
                    NewResultDot()
                }
                HStack(spacing: 6) {
                    Image(systemName: row.state.symbolName)
                        .font(Stanford.ui(14))
                        .foregroundStyle(row.state.color)
                    Text(row.state.title)
                        .font(Stanford.ui(14))
                        .foregroundStyle(row.state.needsPerson ? Stanford.black : Stanford.textSecondary)
                }
                .fixedSize()
            }
            .frame(minHeight: WorkspacePageLayout.rowHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(row.title)
        .accessibilityValue(row.isUnread ? "\(row.state.title), new result" : row.state.title)
        .accessibilityHint("Opens the task")
    }
}
