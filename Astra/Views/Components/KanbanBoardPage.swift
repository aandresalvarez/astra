import SwiftUI
import SwiftData
import ASTRAModels

/// The board when it is a page: `KanbanBoardView` with `fillsPage`.
///
/// It has no toolbar. The columns say how many tasks they hold, a column that
/// is empty appears as a target during a drag, and the "…" of a column or a card
/// holds the rest.
struct KanbanBoardPage: View {
    let tasks: [AgentTask]
    let activities: [PersistentIdentifier: TaskActivityPresentation]
    let onOpenTask: (AgentTask) -> Void
    let onDeleteTask: (AgentTask) -> Void
    let onSetManyDone: (([AgentTask], Bool) -> [AgentTask])?
    let moveTargets: (AgentTask) -> [KanbanCategory]
    let onMoveTask: (AgentTask, KanbanCategory) -> Void
    let dropGeometry: KanbanDropGeometry

    /// The page has one size of card, so only the proportions of the columns
    /// come from the density.
    static let density = KanbanBoardDensity.spacious

    @Environment(\.modelContext) private var modelContext
    @Environment(\.capabilityAttention) private var attention
    @Environment(\.isWorkspaceArchived) private var isArchived
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var today = Date()
    @State private var reopened: Set<PersistentIdentifier> = []
    @State private var isOlderOpen = false
    @State private var note: KanbanCloseNote?
    @State private var taskToDelete: AgentTask?
    @State private var asksToDeleteAllClosed = false
    @State private var cache = KanbanPageContentCache()
    @State private var drag = KanbanPageDrag()
    @State private var waitingTexts = TaskWaitingTexts()

    private var animation: Animation? { reduceMotion ? nil : .snappy(duration: 0.18) }

    var body: some View {
        let stops = attention?.stops.byTask ?? [:]
        let activities = isArchived ? [:] : activities
        let waits = TaskPages.shared.waitingTasks
        let atPage = waits.tasks(among: tasks, activities: activities)
        let content = cache.content(for: tasks, context: KanbanPageContent.Context(
            now: today,
            busy: Set(activities.keys),
            asking: Set(activities.lazy.filter { $0.value.waitsForDecision }.map(\.key))
                .union(stops.keys).union(atPage),
            atPage: atPage,
            reopened: reopened,
            isArchived: isArchived
        ))
        columns(content, activities: activities, waits: waits)
            .overlay(alignment: .topLeading) { KanbanPageDragPreview(drag: drag, now: today) }
            // Over the card in hand, which is as wide as a column and would hide it.
            .overlay(alignment: .bottom) {
                KanbanPageDropTray(drag: drag, categories: hiddenTargets(content), geometry: dropGeometry)
            }
            .coordinateSpace(name: kanbanBoardCoordinateSpace)
            .padding(KanbanBoardLayout.outerPadding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .refreshing(waitingTexts, for: content.waiting, in: modelContext)
            .onReceive(
                NotificationCenter.default.publisher(for: .NSCalendarDayChanged).receive(on: DispatchQueue.main)
            ) { _ in today = Date() }
            .onDisappear { note = nil }
            .confirmationDialog(
                "Delete \"\(taskToDelete?.title ?? "task")\"?",
                isPresented: Binding(get: { taskToDelete != nil }, set: { if !$0 { taskToDelete = nil } }),
                titleVisibility: .visible,
                presenting: taskToDelete
            ) { task in
                Button("Delete", role: .destructive) { onDeleteTask(task) }
                Button("Cancel", role: .cancel) {}
            }
            .confirmationDialog(
                "Delete all closed tasks?",
                isPresented: $asksToDeleteAllClosed,
                titleVisibility: .visible
            ) {
                let closed = content[.done].tasks
                Button("Delete \(closed.count) \(closed.count == 1 ? "task" : "tasks")", role: .destructive) {
                    closed.forEach(onDeleteTask)
                }
                Button("Cancel", role: .cancel) {}
            }
    }

    private func columns(
        _ content: KanbanPageContent, activities: [PersistentIdentifier: TaskActivityPresentation],
        waits: TaskPageWaits
    ) -> some View {
        let categories = content.lanes.map(\.category)
        return ScrollView(.horizontal) {
            HStack(alignment: .top, spacing: KanbanBoardLayout.columnSpacing) {
                ForEach(content.lanes) { lane in
                    KanbanPageLaneView(
                        lane: lane,
                        columns: categories,
                        now: today,
                        emptyText: Self.emptyText(
                            for: lane.category, isBoardEmpty: content.isEmpty, isArchived: isArchived
                        ),
                        waitingTexts: lane.category == .review && !isArchived ? waitingTexts.texts : [:],
                        activities: lane.category == .review ? activities : [:],
                        stops: lane.category == .review ? attention?.stops.byTask ?? [:] : [:],
                        waits: lane.category == .review ? waits : TaskPageWaits(),
                        actions: actions,
                        drag: drag,
                        dropGeometry: dropGeometry,
                        fold: lane.category == .review && !isArchived ? fold(lane.older) : nil,
                        onDeleteAll: lane.category == .done && !isArchived ? { asksToDeleteAllClosed = true } : nil
                    )
                }
            }
            .padding(.horizontal, KanbanBoardWidth.rowInset)
            .padding(.bottom, 6)
        }
    }

    static func emptyText(for category: KanbanCategory, isBoardEmpty: Bool, isArchived: Bool = false) -> String {
        guard category == .review else { return "No closed tasks" }
        if isArchived, isBoardEmpty { return WorkspaceArchiveWords.noTasks }
        return isBoardEmpty ? "Tasks you start here appear on this board." : "Nothing to review"
    }

    /// Only the queue can take a card while it has no column: the agent owns
    /// Running, and Review and Closed are always here.
    private func hiddenTargets(_ content: KanbanPageContent) -> [KanbanCategory] {
        content.lanes.contains { $0.category == .queued } ? [] : [.queued]
    }

    private var actions: KanbanPageActions {
        KanbanPageActions(
            open: onOpenTask,
            togglePin: { TaskPinning.toggle($0, in: modelContext) },
            moveTargets: moveTargets,
            move: move,
            askToDelete: { taskToDelete = $0 },
            isReadOnly: isArchived
        )
    }

    private func move(_ task: AgentTask, to category: KanbanCategory) {
        switch category {
        case .review: reopened.insert(task.persistentModelID)
        case .done: note = nil
        case .drafts, .queued, .running: break
        }
        onMoveTask(task, category)
    }

    private func fold(_ older: [AgentTask]) -> KanbanPageFold {
        KanbanPageFold(
            isOpen: isOlderOpen,
            note: note,
            onToggle: { withAnimation(animation) { isOlderOpen.toggle() } },
            onCloseAll: onSetManyDone.map { setManyDone in { closeAll(older, with: setManyDone) } },
            onUndo: undoCloseAll
        )
    }

    private func closeAll(_ older: [AgentTask], with setManyDone: ([AgentTask], Bool) -> [AgentTask]) {
        withAnimation(animation) {
            let closed = setManyDone(older, true)
            // Asked again about the tasks that stayed, this closes nothing. The
            // note already says why, and its "Undo" is still good.
            if note == nil || !closed.isEmpty {
                note = KanbanCloseNote(closed: closed, of: older)
            }
            isOlderOpen = false
        }
    }

    private func undoCloseAll() {
        guard let note else { return }
        withAnimation(animation) {
            let closed = note.reopenable(in: tasks)
            if !closed.isEmpty { _ = onSetManyDone?(closed, false) }
            self.note = nil
            isOlderOpen = true
        }
    }
}
