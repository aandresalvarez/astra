import AppKit
import SwiftUI
import ASTRAModels

/// The left bar of the window: search, the workspaces and the app menu. It
/// lists no tasks. It takes values and closures; `WorkspaceBarContainerView`
/// owns the data.
struct WorkspaceBarView<Footer: View>: View {
    let list: WorkspaceBarList
    let activity: [UUID: WorkspaceBarActivity]
    /// The selected workspace. While a page over all workspaces is open it keeps
    /// its place in the list, and no row looks selected.
    let selectedID: UUID?
    /// The counts of all workspaces.
    var total = WorkspaceBarActivity()
    var globalPage: WorkspaceGlobalPage?
    var isNarrow = false
    let sortMode: WorkspaceSidebarSortMode
    /// For the note about a workspace that just left the list.
    var archive: WorkspaceArchiveModel?
    let actions: WorkspaceBarActions
    @ViewBuilder let footer: () -> Footer

    @Environment(\.colorScheme) private var contentScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var isListFocused: Bool
    /// Where the arrow keys are. Nil until the keyboard comes here: a new
    /// window can focus the list by itself, and must not draw a ring for that.
    @State private var cursor: WorkspaceBarList.Stop?
    @State private var reorder = WorkspaceBarReorder()

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if isNarrow { narrowHeader } else { header }
            if list.inUseCount == 0 { emptyNote }
            if list.entries.isEmpty { Spacer(minLength: 0) } else { rows }
            if let archive { WorkspaceArchiveNote(model: archive, isNarrow: isNarrow) }
            WorkspaceBarDivider()
            footer()
        }
        // As wide as the column, which can be wider than asked for: the
        // selected row has to reach the sheet.
        .frame(minWidth: isNarrow ? WorkspaceBarLayout.narrowWidth : nil, maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .workspaceBarSurface(contentScheme: contentScheme)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Workspaces")
        .accessibilityIdentifier("WorkspaceBar")
        .onDisappear { reorder.end() }
    }

    // MARK: - Above the list

    private var header: some View {
        VStack(alignment: .leading, spacing: 0) {
            WorkspaceBarSearchRow(action: actions.search)
                .padding(.top, 6)
            allTasksRow
                .padding(.top, 2)
            allCapabilitiesRow
                .padding(.top, 2)
            HStack {
                Text("Workspaces")
                    .font(Stanford.ui(14, weight: .bold))
                    .foregroundStyle(Stanford.workspaceFrameText)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
                addMenu
            }
            .padding(.leading, WorkspaceBarLayout.leadingInset + WorkspaceBarLayout.rowLeadingPadding)
            .padding(.trailing, WorkspaceBarLayout.rowTrailingPadding)
            .frame(height: 34)
            .padding(.top, 10)
        }
    }

    private var narrowHeader: some View {
        VStack(spacing: 0) {
            if let showNames = actions.showNames {
                WorkspaceBarIconButton(symbolName: "sidebar.left", title: "Show names", action: showNames)
                    .frame(height: WorkspaceBarLayout.narrowIconRowHeight)
            }
            WorkspaceBarIconButton(symbolName: "magnifyingglass", title: "Search (⌘F)", action: actions.search)
                .frame(height: WorkspaceBarLayout.narrowIconRowHeight)
            allTasksRow
            allCapabilitiesRow
            addMenu
                .frame(height: WorkspaceBarLayout.narrowIconRowHeight)
            WorkspaceBarDivider()
                .padding(.horizontal, 18)
                .padding(.vertical, 8)
        }
        .padding(.top, 6)
        .frame(maxWidth: .infinity)
    }

    private var allTasksRow: some View {
        WorkspaceBarAllTasksRow(
            activity: total, isSelected: globalPage == .allTasks, isNarrow: isNarrow, action: actions.openAllTasks
        )
    }

    private var allCapabilitiesRow: some View {
        WorkspaceBarAllCapabilitiesRow(
            isSelected: globalPage == .allCapabilities, isNarrow: isNarrow, action: actions.openAllCapabilities
        )
    }

    private var addMenu: some View {
        WorkspaceBarAddMenu(
            sortMode: sortMode, canSort: list.inUseCount > 1, isNarrow: isNarrow, actions: actions
        )
    }

    private var emptyNote: some View {
        Text(WorkspaceAvailabilityPresentation.sidebarEmptyPlaceholder)
            .font(Stanford.ui(13))
            .foregroundStyle(Stanford.workspaceFrameSecondaryText)
            .padding(.horizontal, WorkspaceBarLayout.leadingInset + WorkspaceBarLayout.rowLeadingPadding)
            .padding(.vertical, 8)
            .opacity(isNarrow ? 0 : 1)
            .accessibilityHidden(isNarrow)
    }

    // MARK: - The list

    private var rows: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: isNarrow ? 4 : 2) {
                    ForEach(list.entries) { entry in
                        row(entry).id(entry.id)
                    }
                }
                // Room for the inner curves of the first and the last row.
                .padding(.top, WorkspaceFrameLayout.jointRadius)
                .padding(.bottom, 12)
            }
            .scrollIndicators(.hidden)
            .focusable()
            .focused($isListFocused)
            .focusEffectDisabled()
            .onKeyPress(.downArrow) { moveCursor(by: 1) }
            .onKeyPress(.upArrow) { moveCursor(by: -1) }
            .onKeyPress(.return) { activateCursor() }
            .onKeyPress(keys: WorkspaceKeyViewLoop.keys, action: WorkspaceKeyViewLoop.leave)
            .onChange(of: isListFocused) {
                let cameByKey = isListFocused && NSApp.currentEvent?.type == .keyDown
                cursor = cameByKey ? focusedStop : nil
            }
            .onChange(of: cursor) { if let cursor { proxy.scrollTo(cursor) } }
            // The selection can come from the search panel or a new workspace.
            .onChange(of: selectedID) { revealSelection(with: proxy) }
            // A new order can move it out of sight. Rows that come or go do
            // not: opening the other workspaces must keep the scroll there.
            .onChange(of: list.stops) { old, new in
                if Set(old) == Set(new) { revealSelection(with: proxy) }
            }
            .onAppear { revealSelection(with: proxy) }
        }
    }

    @ViewBuilder
    private func row(_ entry: WorkspaceBarList.Entry) -> some View {
        switch entry {
        case .workspace(let workspace):
            // The list asks for a row again by itself.
            if workspace.isLive {
                let isInUse = !workspace.isArchived
                WorkspaceBarRow(
                    workspace: workspace,
                    activity: (isInUse ? activity[workspace.id] : nil) ?? WorkspaceBarActivity(),
                    isSelected: workspace.id == selectedID && globalPage == nil,
                    isNarrow: isNarrow,
                    isFocused: isFocused(entry.id),
                    reorder: sortMode == .manual && isInUse ? reorder : nil,
                    actions: actions
                )
            }
        case .others(let others):
            WorkspaceBarOthersRow(
                others: others,
                isNarrow: isNarrow,
                isFocused: isFocused(entry.id),
                action: toggleOthers
            )
        case .archived(let archived):
            WorkspaceBarArchivedRow(
                archived: archived,
                isFocused: isFocused(entry.id),
                action: toggleArchived
            )
        }
    }

    // MARK: - Keyboard

    private var focusedStop: WorkspaceBarList.Stop? {
        guard let cursor, list.stops.contains(cursor) else {
            return selectedID.map(WorkspaceBarList.Stop.workspace) ?? list.stops.first
        }
        return cursor
    }

    private func isFocused(_ stop: WorkspaceBarList.Stop) -> Bool {
        isListFocused && cursor != nil && focusedStop == stop
    }

    private func moveCursor(by step: Int) -> KeyPress.Result {
        cursor = list.stop(from: focusedStop, by: step)
        return .handled
    }

    private func activateCursor() -> KeyPress.Result {
        let stop = focusedStop
        guard let entry = list.entries.first(where: { $0.id == stop }) else { return .ignored }
        switch entry {
        case .workspace(let workspace): actions.open(workspace)
        case .others: toggleOthers()
        case .archived: toggleArchived()
        }
        return .handled
    }

    private func toggleOthers() {
        guard case .others(let others)? = list.entries.first(where: { $0.id == .others }) else { return }
        withAnimation(AstraMotion.disclosure(reduceMotion: reduceMotion)) {
            actions.setOthersOpen(!others.isOpen)
        }
    }

    private func toggleArchived() {
        guard case .archived(let archived)? = list.entries.first(where: { $0.id == .archived }) else { return }
        withAnimation(AstraMotion.disclosure(reduceMotion: reduceMotion)) {
            actions.setArchivedOpen(!archived.isOpen)
        }
    }

    private func revealSelection(with proxy: ScrollViewProxy) {
        guard let selectedID else { return }
        proxy.scrollTo(WorkspaceBarList.Stop.workspace(selectedID))
    }
}

/// Opens the search panel. The shortcut itself belongs to the window.
private struct WorkspaceBarSearchRow: View {
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass")
                    .font(Stanford.ui(13, weight: .medium))
                    .frame(width: 22)
                Text("Search").font(Stanford.ui(15, weight: .medium))
                Spacer(minLength: 0)
                Text("⌘F").font(Stanford.ui(12)).foregroundStyle(Stanford.workspaceFrameSecondaryText)
            }
            .foregroundStyle(Stanford.workspaceFrameText)
            .padding(.leading, WorkspaceBarLayout.rowLeadingPadding)
            .padding(.trailing, WorkspaceBarLayout.rowTrailingPadding)
            .frame(height: Stanford.sidebarWorkspaceRowHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background { WorkspaceBarRowBackground(isSelected: false, isHovered: isHovered) }
        .padding(.leading, WorkspaceBarLayout.leadingInset)
        .onHover { isHovered = $0 }
        .help("Search tasks and workspaces (⌘F)")
        .accessibilityLabel("Search")
    }
}

/// The disclosure of "Other workspaces". Closed, it shows what happens in the
/// workspaces it hides.
private struct WorkspaceBarOthersRow: View {
    let others: WorkspaceBarList.Others
    let isNarrow: Bool
    let isFocused: Bool
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            label.contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background { WorkspaceBarRowBackground(isSelected: false, isHovered: isHovered, isFocused: isFocused) }
        .padding(.leading, WorkspaceBarLayout.leadingInset)
        .padding(.top, isNarrow ? 0 : 6)
        .onHover { isHovered = $0 }
        .help(tooltip)
        .accessibilityLabel(WorkspaceBarText.others(others.count))
        .accessibilityValue(WorkspaceBarText.othersValue(others))
    }

    private var tooltip: String {
        let verb = others.isOpen ? "Hide the other workspaces" : "Show the other workspaces"
        return ([verb] + others.hiddenActivity.phrases).joined(separator: "\n")
    }

    @ViewBuilder
    private var label: some View {
        if isNarrow {
            // The mark stands on the corner, as on a tile: beside the words it
            // cuts them.
            Text(others.isOpen ? "Fewer" : "\(others.hiddenCount) more")
                .font(Stanford.ui(12))
                .foregroundStyle(Stanford.workspaceFrameSecondaryText)
                .fixedSize()
                .overlay(alignment: .topTrailing) {
                    WorkspaceBarTileMark(activity: others.hiddenActivity, isSelected: false)
                        .offset(x: 12, y: -12)
                }
                .padding(.trailing, WorkspaceBarLayout.leadingInset)
                .frame(maxWidth: .infinity)
                .frame(height: WorkspaceBarLayout.narrowIconRowHeight)
        } else {
            WorkspaceBarDisclosureLabel(title: WorkspaceBarText.others(others.count), isOpen: others.isOpen) {
                WorkspaceBarSignals(activity: others.hiddenActivity)
            }
        }
    }
}

/// The disclosure of the workspaces nobody uses any more. The narrow bar does
/// not have it.
private struct WorkspaceBarArchivedRow: View {
    let archived: WorkspaceBarList.Archived
    let isFocused: Bool
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            WorkspaceBarDisclosureLabel(
                title: WorkspaceBarText.archived(archived.count), isOpen: archived.isOpen
            ) { EmptyView() }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background { WorkspaceBarRowBackground(isSelected: false, isHovered: isHovered, isFocused: isFocused) }
        .padding(.leading, WorkspaceBarLayout.leadingInset)
        .padding(.top, 6)
        .onHover { isHovered = $0 }
        .help(archived.isOpen ? "Hide the archived workspaces" : "Show the archived workspaces")
        .accessibilityLabel(WorkspaceBarText.archived(archived.count))
        .accessibilityValue(archived.isOpen ? "Open" : "Closed")
    }
}

private struct WorkspaceBarDisclosureLabel<Trailing: View>: View {
    let title: String
    let isOpen: Bool
    @ViewBuilder let trailing: () -> Trailing

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "chevron.right")
                .font(Stanford.ui(10, weight: .semibold))
                .rotationEffect(.degrees(isOpen ? 90 : 0))
            Text(title).font(Stanford.ui(13, weight: .semibold)).lineLimit(1)
            Spacer(minLength: 4)
            trailing()
        }
        .foregroundStyle(Stanford.workspaceFrameText)
        .padding(.leading, WorkspaceBarLayout.rowLeadingPadding)
        .padding(.trailing, WorkspaceBarLayout.rowTrailingPadding)
        .frame(height: Stanford.sidebarWorkspaceRowHeight)
    }
}
