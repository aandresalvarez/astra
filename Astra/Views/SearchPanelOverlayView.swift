import SwiftUI
import SwiftData
import ASTRAModels
import ASTRAPersistence
import ASTRACore

// MARK: - Search Panel Overlay
//
// Extracted from TaskSidebarView.swift: the overlay is a self-contained
// surface (own query, own state, own dismissal) and the sidebar file sits
// against its architecture line budget.

struct SearchPanelOverlayContainer: View {
    // Unsorted on purpose: `SearchPanelOverlayResults` orders by date itself
    // before it takes a prefix, so a SQL `ORDER BY` on the unindexed, all-zero
    // `queuePosition` bought nothing and cost a full external sort of the
    // table. See `TaskSidebarContainerView` for the full story.
    @Query private var tasks: [AgentTask]

    let workspaces: [Workspace]
    @Binding var selectedTask: AgentTask?
    @Binding var selectedWorkspace: Workspace?
    @Binding var isActive: Bool

    var body: some View {
        SearchPanelOverlay(
            tasks: tasks,
            workspaces: workspaces,
            selectedTask: $selectedTask,
            selectedWorkspace: $selectedWorkspace,
            isActive: $isActive
        )
    }
}

struct SearchPanelOverlay: View {
    let tasks: [AgentTask]
    let workspaces: [Workspace]
    @Binding var selectedTask: AgentTask?
    @Binding var selectedWorkspace: Workspace?
    @Binding var isActive: Bool
    @Environment(\.modelContext) private var modelContext
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.usesWorkspaceShell) private var usesWorkspaceShell
    @State private var searchText = ""
    @State private var keyboard = SearchPanelKeyboard()
    @State private var selection = SearchPanelSelectionModel()

    private var presentationAnimation: Animation? {
        AstraMotion.disclosure(reduceMotion: reduceMotion)
    }

    private func dismiss() {
        keyboard.release()
        withAnimation(presentationAnimation) {
            isActive = false
            searchText = ""
        }
    }

    /// Escape ends a composition before it closes the panel. An Escape the
    /// field leaves alone still reaches the panel, so both ask here.
    @discardableResult
    private func dismissOnEscape() -> Bool {
        guard !keyboard.isComposing else { return false }
        dismiss()
        return true
    }

    // MARK: Results

    /// Reads every task, so `body` calls it once and hands the result around.
    private func makeList() -> SearchPanelList {
        usesWorkspaceShell
            ? SearchPanelOverlayResults.navigationList(searchText: searchText, tasks: tasks, workspaces: workspaces)
            : SearchPanelOverlayResults.classicList(searchText: searchText, tasks: tasks, workspaces: workspaces)
    }

    /// A key can arrive before the view has drawn the last letter.
    private func upToDate(_ shown: SearchPanelList) -> SearchPanelList {
        shown.query == SearchPanelList.query(of: searchText) ? shown : makeList()
    }

    /// A text field writes its text again on Return, before it submits. The
    /// selection starts over only when the person searches for something else.
    private func setSearchText(_ text: String, _ scroll: ScrollViewProxy) {
        guard text != searchText else { return }
        let isSameSearch = SearchPanelList.query(of: text) == SearchPanelList.query(of: searchText)
        searchText = text
        guard !isSameSearch else { return }
        selection.restart()
        scroll.scrollTo(SearchPanelResultsView.topID, anchor: .top)
    }

    /// The arrows stay with an input method that is composing.
    private func moveSelection(by offset: Int, in shown: SearchPanelList, _ scroll: ScrollViewProxy) -> KeyPress.Result {
        guard !keyboard.isComposing else { return .ignored }
        let list = upToDate(shown)
        selection.move(by: offset, in: list)
        reveal(selection.rowID(in: list), in: list, scroll)
        return .handled
    }

    /// The first row brings its heading into sight, and the last one the space
    /// under it.
    private func reveal(_ id: PersistentIdentifier?, in list: SearchPanelList, _ scroll: ScrollViewProxy) {
        guard let id else { return }
        if id == list.rowIDs.first {
            scroll.scrollTo(SearchPanelResultsView.topID, anchor: .top)
        } else if id == list.rowIDs.last {
            scroll.scrollTo(SearchPanelResultsView.bottomID, anchor: .bottom)
        } else {
            scroll.scrollTo(id)
        }
    }

    private func openSelection(in shown: SearchPanelList) {
        guard keyboard.isSubmitting else { return }
        let list = upToDate(shown)
        if let row = list.row(selection.rowID(in: list)) { open(row) }
    }

    private func open(_ row: SearchPanelRow) {
        switch row.target {
        case .workspace(let workspace):
            guard workspace.isLive else { return }
            selectedWorkspace = workspace
            selectedTask = nil
        case .task(let task):
            guard task.isLive else { return }
            selectedTask = task
        }
        dismiss()
    }

    private func toggleMark(_ row: SearchPanelRow) {
        guard !row.isArchived else { return }
        switch row.target {
        case .workspace(let workspace):
            guard workspace.isLive else { return }
            workspace.isStarred.toggle()
            workspace.updatedAt = Date()
            WorkspacePersistenceCoordinator.saveAndAutoExport(workspace: workspace, modelContext: modelContext)
        case .task(let task):
            guard task.isLive else { return }
            TaskPinning.toggle(task, in: modelContext)
        }
    }

    // MARK: View

    /// The one of the number pad too: the field submits on both.
    private static let returnKeys: Set<KeyEquivalent> = [.return, KeyEquivalent("\u{3}")]

    var body: some View {
        let list = makeList()
        ZStack {
            Stanford.scrim.opacity(0.25)
                .ignoresSafeArea()
                .onTapGesture { dismiss() }

            ScrollViewReader { scroll in
                VStack(spacing: 0) {
                    searchField(list, scroll)
                    Divider()
                    SearchPanelResultsView(
                        list: list,
                        selection: selection,
                        usesNavigationStyle: usesWorkspaceShell,
                        hasText: !searchText.isEmpty,
                        actions: SearchPanelRowActions(open: open, toggleMark: toggleMark)
                    )
                }
            }
            .modifier(SearchPanelSurface(usesNavigationStyle: usesWorkspaceShell))
            .onExitCommand { dismissOnEscape() }
        }
        .transition(.opacity)
    }

    private func searchField(_ list: SearchPanelList, _ scroll: ScrollViewProxy) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .font(Stanford.ui(15))
                .foregroundStyle(.secondary)

            TextField(
                usesWorkspaceShell ? "Search workspaces and tasks" : "Search tasks and workspaces",
                text: Binding(get: { searchText }, set: { setSearchText($0, scroll) })
            )
            .textFieldStyle(.plain)
            .font(Stanford.ui(16))
            .takesKeyboardWhenPresented(keyboard)
            .onKeyPress(.downArrow) { moveSelection(by: 1, in: list, scroll) }
            .onKeyPress(.upArrow) { moveSelection(by: -1, in: list, scroll) }
            // The panel's `onExitCommand` misses an Escape pressed
            // just after opening on macOS 15.
            .onKeyPress(.escape) { dismissOnEscape() ? .handled : .ignored }
            .onKeyPress(keys: Self.returnKeys) { _ in
                keyboard.returnWentDown()
                return .ignored
            }
            .onSubmit { openSelection(in: list) }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .frame(height: usesWorkspaceShell ? 50 : nil)
    }
}

/// The card, and where it hangs in the window.
private struct SearchPanelSurface: ViewModifier {
    let usesNavigationStyle: Bool

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: Stanford.radiusLarge)
        content
            .frame(width: usesNavigationStyle ? 580 : 520)
            .background(Stanford.cardBackground)
            .clipShape(shape)
            .overlay { if usesNavigationStyle { shape.strokeBorder(Stanford.borderRest) } }
            .shadow(color: .black.opacity(usesNavigationStyle ? 0.25 : 0.2), radius: 20, y: 8)
            .padding(.top, usesNavigationStyle ? 90 : 60)
            .padding(.bottom, usesNavigationStyle ? 24 : 0)
            .frame(maxHeight: .infinity, alignment: .top)
            // The header row of the window reaches under the title bar, and the
            // panel hangs from the same edge.
            .ignoresSafeArea(.container, edges: usesNavigationStyle ? .top : [])
    }
}
