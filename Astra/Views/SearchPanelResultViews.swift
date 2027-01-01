import SwiftUI
import SwiftData
import ASTRACore

/// What a row of the search panel can do.
struct SearchPanelRowActions {
    var open: (SearchPanelRow) -> Void = { _ in }
    /// Pins a task, stars a workspace.
    var toggleMark: (SearchPanelRow) -> Void = { _ in }
}

/// The list under the search field. It reads the selection itself, so an arrow
/// key draws these rows again and leaves the search alone.
struct SearchPanelResultsView: View {
    /// The ends of the content, which are a little outside the first and the
    /// last row.
    static let topID = "SearchPanelTop"
    static let bottomID = "SearchPanelBottom"

    let list: SearchPanelList
    let selection: SearchPanelSelectionModel
    let usesNavigationStyle: Bool
    /// Spaces count: the field is not empty.
    let hasText: Bool
    let actions: SearchPanelRowActions

    var body: some View {
        let selectedID = selection.rowID(in: list)
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                Color.clear.frame(height: 0).id(Self.topID)
                if usesNavigationStyle {
                    navigationRows(selectedID)
                } else {
                    classicRows(selectedID)
                }
            }
        }
        .scrollBounceBehavior(usesNavigationStyle ? .basedOnSize : .automatic)
        .frame(maxHeight: usesNavigationStyle ? SearchPanelNavigationMetrics.listHeight(of: list) : 350)
    }

    private func bottomSpace(_ height: CGFloat) -> some View {
        Color.clear
            .frame(height: height)
            .contentShape(Rectangle())
            .reportsPointer(to: selection, over: nil, in: list)
            .id(Self.bottomID)
    }

    // MARK: Workspace navigation

    @ViewBuilder
    private func navigationRows(_ selectedID: PersistentIdentifier?) -> some View {
        ForEach(list.sections) { section in
            SearchPanelNavigationHeading(title: section.group.title)
                .reportsPointer(to: selection, over: nil, in: list)
            ForEach(section.rows) { row in
                SearchPanelNavigationRow(row: row, isSelected: row.id == selectedID, actions: actions)
                    .reportsPointer(to: selection, over: row.id, in: list)
                    .id(row.id)
            }
        }
        if list.rows.isEmpty {
            Text(list.query.isEmpty ? "No tasks yet." : "No workspaces or tasks match “\(list.query)”.")
                .font(Stanford.ui(14))
                .foregroundStyle(Stanford.textSecondary)
                .lineLimit(2)
                .padding(.horizontal, SearchPanelNavigationMetrics.textInset)
                .frame(maxWidth: .infinity, alignment: .leading)
                .frame(height: SearchPanelNavigationMetrics.emptyHeight)
        } else {
            bottomSpace(SearchPanelNavigationMetrics.bottomSpace)
        }
    }

    // MARK: Without workspace navigation

    @ViewBuilder
    private func classicRows(_ selectedID: PersistentIdentifier?) -> some View {
        let workspaces = list.sections.first { $0.group == .workspaces }?.rows ?? []
        let tasks = list.sections.first { $0.group != .workspaces }?.rows ?? []
        if !workspaces.isEmpty {
            classicHeading("Workspaces", top: 10)
            classicRows(workspaces, selectedID)
        }
        classicHeading(hasText ? "Tasks" : "Recent tasks", top: workspaces.isEmpty ? 10 : 14)
        classicRows(tasks, selectedID)
        if list.rows.isEmpty {
            Text("No results found")
                .font(Stanford.ui(13))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 20)
        }
        bottomSpace(8)
    }

    private func classicRows(_ rows: [SearchPanelRow], _ selectedID: PersistentIdentifier?) -> some View {
        ForEach(rows) { row in
            SearchPanelClassicRow(row: row, isSelected: row.id == selectedID, actions: actions)
                .reportsPointer(to: selection, over: row.id, in: list)
                .id(row.id)
        }
    }

    private func classicHeading(_ title: String, top: CGFloat) -> some View {
        Text(title)
            .font(Stanford.caption(11).weight(.medium))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 16)
            .padding(.top, top)
            .padding(.bottom, 4)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .reportsPointer(to: selection, over: nil, in: list)
    }
}

private extension View {
    /// See `SearchPanelPointer`.
    func reportsPointer(
        to selection: SearchPanelSelectionModel, over row: PersistentIdentifier?, in list: SearchPanelList
    ) -> some View {
        onContinuousHover(coordinateSpace: .global) { phase in
            if case .active(let location) = phase { selection.pointerIsAt(location, over: row, in: list) }
        }
    }
}

// MARK: - Workspace navigation

/// The rows have fixed heights, so the panel can be as high as its content
/// without measuring it.
@MainActor
enum SearchPanelNavigationMetrics {
    static let headingHeight: CGFloat = 32
    static let rowHeight: CGFloat = 38
    static let bottomSpace: CGFloat = 8
    static let emptyHeight: CGFloat = 56
    static let maximumListHeight: CGFloat = 530
    /// From the edge of the panel to the fill of the selected row, and to the
    /// text and the tiles.
    static let rowInset: CGFloat = 8
    static let textInset: CGFloat = 18

    static func listHeight(of list: SearchPanelList) -> CGFloat {
        guard !list.rows.isEmpty else { return emptyHeight }
        let content = CGFloat(list.sections.count) * headingHeight + CGFloat(list.rows.count) * rowHeight
        return min(content + bottomSpace, maximumListHeight)
    }
}

private struct SearchPanelNavigationHeading: View {
    let title: String

    var body: some View {
        Text(title)
            .font(Stanford.ui(12, weight: .semibold))
            .foregroundStyle(Stanford.textSecondary)
            .padding(.horizontal, SearchPanelNavigationMetrics.textInset)
            .padding(.bottom, 4)
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(height: SearchPanelNavigationMetrics.headingHeight, alignment: .bottom)
            .contentShape(Rectangle())
            .accessibilityAddTraits(.isHeader)
    }
}

struct SearchPanelNavigationRow: View {
    let row: SearchPanelRow
    let isSelected: Bool
    let actions: SearchPanelRowActions

    var body: some View {
        Button { actions.open(row) } label: {
            HStack(spacing: 10) {
                if let tile = row.tile {
                    WorkspaceTile(look: tile)
                } else {
                    Color.clear.frame(width: 22, height: 22)
                }
                Text(row.isTask ? KanbanTaskCardView.displayTitle(for: row.title) : row.title)
                    .font(Stanford.ui(15, weight: row.isTask && !row.hasNewResult ? .regular : .semibold))
                    .foregroundStyle(Stanford.black)
                    .lineLimit(1)
                    .layoutPriority(1)
                    .help(row.title)
                Spacer(minLength: 12)
                if row.hasNewResult { NewResultDot() }
                if row.isTask, let name = row.workspaceName {
                    Text(name)
                        .font(Stanford.ui(13))
                        .foregroundStyle(Stanford.textSecondary)
                        .lineLimit(1)
                        .layoutPriority(1)
                        .help(name)
                }
                if row.isArchived { WorkspaceArchivedMark() }
                Image(systemName: "return")
                    .font(Stanford.ui(11, weight: .semibold))
                    .foregroundStyle(Stanford.textSecondary)
                    .frame(width: 16)
                    .opacity(isSelected ? 1 : 0)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, SearchPanelNavigationMetrics.textInset - SearchPanelNavigationMetrics.rowInset)
            .frame(height: SearchPanelNavigationMetrics.rowHeight)
            .background(
                isSelected ? Stanford.selectionFill : .clear,
                in: RoundedRectangle(cornerRadius: Stanford.radiusMedium, style: .continuous)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .contextMenu {
            if !row.isArchived {
                Button { actions.toggleMark(row) } label: {
                    if row.isTask {
                        Label(row.isMarked ? "Unpin" : "Pin", systemImage: row.isMarked ? "pin.slash" : "pin")
                    } else {
                        Label(row.isMarked ? "Remove star" : "Add star", systemImage: row.isMarked ? "star.slash" : "star")
                    }
                }
            }
        }
        .padding(.horizontal, SearchPanelNavigationMetrics.rowInset)
    }
}

// MARK: - Without workspace navigation

struct SearchPanelClassicRow: View {
    let row: SearchPanelRow
    let isSelected: Bool
    let actions: SearchPanelRowActions

    var body: some View {
        HStack(spacing: 6) {
            Button { actions.open(row) } label: {
                HStack(spacing: 10) {
                    Image(systemName: row.isTask ? "bubble.left" : "folder.fill")
                        .font(Stanford.ui(13))
                        .foregroundStyle(.secondary)
                        .frame(width: 18)
                    if row.isTask {
                        taskLabel
                    } else {
                        Text(row.title)
                            .font(Stanford.ui(14))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(row.title)
                        Spacer()
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(isSelected ? .isSelected : [])

            if row.isArchived {
                WorkspaceArchivedMark(size: 11).frame(height: 24)
            } else {
                markButton
            }
        }
        .padding(.leading, 16)
        .padding(.trailing, 12)
        .padding(.vertical, 7)
        .background(isSelected ? Color.primary.opacity(0.06) : .clear)
    }

    private var markButton: some View {
        Button { actions.toggleMark(row) } label: {
            Image(systemName: markSymbolName)
                .font(Stanford.ui(13, weight: .semibold))
                .foregroundStyle(row.isMarked ? Stanford.lagunita : .secondary)
                .frame(width: 26, height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(row.isTask ? "\(markVerb) task" : "\(markVerb) workspace")
        .accessibilityLabel("\(markVerb) \(row.title)")
    }

    @ViewBuilder
    private var taskLabel: some View {
        SidebarTaskTitleText(
            presentation: Formatters.sidebarTaskTitlePresentation(row.title),
            font: Stanford.ui(14, weight: row.isUnread ? .semibold : .regular)
        )
        .layoutPriority(1)
        Spacer()
        if let name = row.workspaceName {
            Text(Formatters.shortenIdentifierTokens(name, maxTokenLength: 24, keepEachSide: 8))
                .font(Stanford.caption(11))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
                .help(name)
        }
    }

    private var markSymbolName: String {
        let name = row.isTask ? "pin" : "star"
        return row.isMarked ? "\(name).fill" : name
    }

    private var markVerb: String {
        if row.isTask { return row.isMarked ? "Unpin" : "Pin" }
        return row.isMarked ? "Unstar" : "Star"
    }
}
