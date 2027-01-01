import AppKit
import SwiftData
import SwiftUI
import ASTRAModels

/// What the page asks the window to do.
@MainActor
struct AllTasksActions {
    var openTask: (AgentTask) -> Void
    /// Opens the Tasks page of a workspace.
    var openWorkspace: (Workspace) -> Void
    var deleteTask: (AgentTask) -> Void = { _ in }
}

/// The page, with the reason of each task that waits for the person. It is a
/// view of its own so that the window does not read the groups.
struct AllTasksPageWithReasons: View, Equatable {
    let model: WorkspaceBarActivityModel
    let state: AllTasksPageState
    let actions: AllTasksActions

    @Environment(\.modelContext) private var modelContext
    @State private var reasons = TaskWaitingTexts()

    /// The window builds this for each piece of a streamed answer.
    static func == (lhs: Self, rhs: Self) -> Bool { lhs.model === rhs.model && lhs.state === rhs.state }

    var body: some View {
        AllTasksPage(model: model, state: state, waitingText: reasons.texts, actions: actions)
            .equatable()
            .refreshing(reasons, for: waitingTasks, in: modelContext)
    }

    private var waitingTasks: [AgentTask] {
        model.tasks(withIDs: model.allTasks?.needsYouTaskIDs ?? [])
    }
}

/// The tasks of every workspace, in one list: what needs the person, what runs
/// and waits, what is new, and the rest by date.
///
/// It has no query. `WorkspaceBarActivityModel` makes the groups while the page
/// is on screen, with the counts of the bar and from the same list of tasks.
/// The window builds this view again for each piece of a streamed answer, so it
/// is compared by what it shows.
struct AllTasksPage: View, Equatable {
    let model: WorkspaceBarActivityModel
    let state: AllTasksPageState
    /// Why each task of "Needs you" waits, in one line.
    var waitingText: [PersistentIdentifier: String] = [:]
    let actions: AllTasksActions

    @Environment(\.modelContext) private var modelContext
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var isListFocused: Bool
    /// Where the arrow keys are. Nil until the keyboard comes here.
    @State private var cursor: PersistentIdentifier?
    @State private var cache = AllTasksItemCache()
    @State private var renaming = TaskRenaming()
    @State private var taskToDelete: AgentTask?

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.model === rhs.model && lhs.state === rhs.state && lhs.waitingText == rhs.waitingText
    }

    var body: some View {
        let content = model.allTasks
        let items = content.map { cache.items(of: $0, matching: state.text, isOlderOpen: state.isOlderOpen) } ?? []
        ScrollViewReader { proxy in
            GeometryReader { geometry in
                list(items, day: content?.day ?? .distantPast, layout: AllTasksLayout(pageWidth: geometry.size.width))
            }
            // The results of a search start at the top, and so does a new visit.
            .onChange(of: state.text) { scrollToTop(items, proxy) }
            .onChange(of: state.visit) {
                cursor = nil
                scrollToTop(items, proxy)
            }
            .onChange(of: state.listFocusRequest) {
                guard let first = items.lazy.compactMap(\.row).first else { return }
                isListFocused = true
                cursor = first.id
            }
            .onChange(of: cursor) {
                if let cursor { proxy.scrollTo(AllTasksItem.ID.task(cursor)) }
            }
        }
        .overlay(alignment: .top) {
            if content != nil, items.isEmpty { emptyNote }
        }
        .background(Stanford.canvasBackground)
        .modifier(TaskRenameAlert(renaming: renaming, onRename: model.refreshAllTasks))
        .confirmationDialog(
            "Delete \"\(taskToDelete.flatMap { $0.isLive ? $0.title : nil } ?? "task")\"?",
            isPresented: Binding(get: { taskToDelete != nil }, set: { if !$0 { taskToDelete = nil } }),
            titleVisibility: .visible,
            presenting: taskToDelete
        ) { task in
            Button("Delete", role: .destructive) { if task.isLive { actions.deleteTask(task) } }
            Button("Cancel", role: .cancel) {}
        }
        .onAppear { model.showAllTasks() }
        .onDisappear { model.hideAllTasks() }
        // It can come from any thread.
        .onReceive(
            NotificationCenter.default.publisher(for: .NSCalendarDayChanged).receive(on: DispatchQueue.main)
        ) { _ in model.refreshAllTasks() }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("All tasks")
        .accessibilityIdentifier("AllTasksPage")
    }

    private func list(_ items: [AllTasksItem], day: Date, layout: AllTasksLayout) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(items) { item in
                    switch item {
                    case .group(let group, let count, let isOpen):
                        AllTasksGroupTitle(group: group, count: count, isOpen: isOpen, toggle: toggleOlder)
                    case .task(let row, let isFirst, let isLast):
                        AllTasksRowView(
                            row: row,
                            reason: row.group == .needsYou ? row.decision ?? waitingText[row.id] : nil,
                            layout: layout,
                            day: day,
                            isFirst: isFirst,
                            isLast: isLast,
                            isFocused: isListFocused && cursor == row.id,
                            actions: rowActions(for: row.id)
                        )
                        .equatable()
                    }
                }
            }
            .frame(maxWidth: WorkspacePageLayout.columnWidth)
            .padding(.horizontal, WorkspacePageLayout.horizontalPadding)
            .padding(.bottom, WorkspacePageLayout.verticalPadding)
            .frame(maxWidth: .infinity)
        }
        .focusable()
        .focused($isListFocused)
        .focusEffectDisabled()
        .onKeyPress(.downArrow) { moveCursor(by: 1, in: items) }
        .onKeyPress(.upArrow) { moveCursor(by: -1, in: items) }
        .onKeyPress(.return) {
            guard let cursor else { return .ignored }
            open(cursor)
            return .handled
        }
        .onKeyPress(keys: WorkspaceKeyViewLoop.keys, action: WorkspaceKeyViewLoop.leave)
        .onChange(of: isListFocused) { if !isListFocused { cursor = nil } }
    }

    private var emptyNote: some View {
        let text = AllTasksContent.trimmed(state.text)
        return Text(text.isEmpty ? "Tasks from every workspace appear here." : "No tasks match “\(text)”.")
            .font(Stanford.ui(15))
            .foregroundStyle(Stanford.textSecondary)
            .frame(maxWidth: WorkspacePageLayout.columnWidth, alignment: .leading)
            .padding(.horizontal, WorkspacePageLayout.horizontalPadding)
            .padding(.top, WorkspacePageLayout.verticalPadding)
    }

    // MARK: Actions

    private func rowActions(for id: PersistentIdentifier) -> AllTasksRowActions {
        AllTasksRowActions(
            open: { open(id) },
            togglePin: { togglePin(id) },
            openWorkspace: {
                if let workspace = model.task(id)?.workspace, workspace.isLive { actions.openWorkspace(workspace) }
            },
            task: { model.task(id) },
            rename: renaming.begin,
            askToDelete: { taskToDelete = $0 }
        )
    }

    private func open(_ id: PersistentIdentifier) {
        // The row of a task that was just deleted stays for a moment.
        if let task = model.task(id) { actions.openTask(task) }
    }

    private func togglePin(_ id: PersistentIdentifier) {
        guard let task = model.task(id) else { return }
        TaskPinning.toggle(task, in: modelContext)
        withAnimation(AstraMotion.disclosure(reduceMotion: reduceMotion)) { model.refreshAllTasks() }
    }

    private func toggleOlder() {
        withAnimation(AstraMotion.disclosure(reduceMotion: reduceMotion)) { state.isOlderOpen.toggle() }
    }

    // MARK: Keyboard

    private func moveCursor(by offset: Int, in items: [AllTasksItem]) -> KeyPress.Result {
        cursor = AllTasksItem.moved(from: cursor, by: offset, in: items)
        return .handled
    }

    private func scrollToTop(_ items: [AllTasksItem], _ proxy: ScrollViewProxy) {
        if let first = items.first { proxy.scrollTo(first.id, anchor: .top) }
    }
}

extension AllTasksItem {
    /// The task an arrow key moves to: past the titles, and it stops at both
    /// ends. A cursor whose task is gone starts again at the first one.
    static func moved(
        from id: PersistentIdentifier?, by offset: Int, in items: [AllTasksItem]
    ) -> PersistentIdentifier? {
        let ids = items.compactMap { $0.row?.id }
        guard let last = ids.indices.last else { return nil }
        guard let id, let index = ids.firstIndex(of: id) else { return ids[0] }
        return ids[min(max(index + offset, 0), last)]
    }
}
