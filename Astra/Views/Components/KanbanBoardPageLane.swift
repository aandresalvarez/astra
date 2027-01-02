import SwiftUI
import SwiftData
import ASTRAModels

/// One column of the page: a title with its count, and the cards below it.
struct KanbanPageLaneView: View {
    let lane: KanbanPageContent.Lane
    /// All the columns on the page; they share its width.
    let columns: [KanbanCategory]
    let now: Date
    let emptyText: String
    let waitingTexts: [PersistentIdentifier: String]
    let activities: [PersistentIdentifier: TaskActivityPresentation]
    var stops: [PersistentIdentifier: CapabilityStop] = [:]
    var waits = TaskPageWaits()
    let actions: KanbanPageActions
    let drag: KanbanPageDrag
    let dropGeometry: KanbanDropGeometry
    /// Review only.
    var fold: KanbanPageFold?
    /// Closed only: asks before it deletes them all.
    var onDeleteAll: (() -> Void)?

    /// Closed shows this many cards, and the rest after a click.
    static let closedLimit = 6

    @State private var showsAllClosed = false
    @State private var isHovered = false
    @State private var isMenuOpen = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var category: KanbanCategory { lane.category }

    private var shownTasks: [AgentTask] {
        guard category == .done, !showsAllClosed else { return lane.tasks }
        return Array(lane.tasks.prefix(Self.closedLimit))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header
            ScrollView(.vertical) {
                LazyVStack(alignment: .leading, spacing: 8) {
                    cards
                }
            }
            .frame(maxHeight: .infinity)
        }
        .padding(10)
        .kanbanColumnWidth(category, among: columns)
        .background { KanbanPageLaneSurface(drag: drag, category: category) }
        .recordsKanbanFrame { dropGeometry.columnFrames[category] = $0 }
        .onDisappear { dropGeometry.columnFrames[category] = nil }
        .onHover { isHovered = $0 }
    }

    @ViewBuilder
    private var cards: some View {
        ForEach(shownTasks, id: \.persistentModelID) { card($0) }

        if let fold {
            if !lane.older.isEmpty {
                KanbanPageFoldRow(fold: fold, count: lane.older.count)
                if fold.isOpen {
                    ForEach(lane.older, id: \.persistentModelID) { card($0) }
                }
            }
            if let note = fold.note {
                KanbanPageNoteRow(note: note, onUndo: fold.onUndo)
            }
        }

        let hidden = lane.tasks.count - shownTasks.count
        if hidden > 0 {
            WorkspacePageVerb("Show \(hidden) older") {
                withAnimation(reduceMotion ? nil : .snappy(duration: 0.18)) { showsAllClosed = true }
            }
            .padding(.horizontal, 4)
            .padding(.vertical, 6)
        }

        if lane.count == 0, fold?.note == nil {
            Text(emptyText)
                .font(Stanford.ui(13))
                .foregroundStyle(Stanford.textSecondary)
                .padding(.horizontal, 4)
                .padding(.vertical, 6)
        }
    }

    private func card(_ task: AgentTask) -> some View {
        let activity = activities.isEmpty ? nil : activities[task.persistentModelID]
        // The row can outlive its task by one pass, and a deleted one is not read.
        let stop = stops.isEmpty || !task.isLive || task.status != .failed ? nil : stops[task.persistentModelID]
        let wait = waits.byTask.isEmpty || !task.isLive ? nil : waits.wait(of: task, activity: activity)
        return KanbanPageCardRow(
            task: task,
            category: category,
            now: now,
            waitingText: wait.map(TaskPageWords.waiting) ?? activity?.decisionText ?? stop?.sentence
                ?? (waitingTexts.isEmpty ? nil : waitingTexts[task.persistentModelID]),
            activity: activity,
            stop: stop,
            wait: wait,
            actions: actions,
            drag: drag,
            dropGeometry: dropGeometry
        )
    }

    private var header: some View {
        HStack(spacing: 8) {
            HStack(spacing: 8) {
                Text(category.displayTitle)
                    .font(Stanford.ui(13, weight: .semibold))
                    .foregroundStyle(Stanford.black)
                Text("\(lane.count)")
                    .font(Stanford.ui(13))
                    .foregroundStyle(Stanford.textSecondary)
                    .monospacedDigit()
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(category.displayTitle), \(lane.count) \(lane.count == 1 ? "task" : "tasks")")
            .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
            if let onDeleteAll, !lane.tasks.isEmpty {
                columnMenu(onDeleteAll)
            }
        }
        .padding(.horizontal, 4)
        // The menu comes and goes with the pointer; the header keeps its height.
        .frame(height: 20)
    }

    private func columnMenu(_ onDeleteAll: @escaping () -> Void) -> some View {
        AppMenu(name: "More actions for closed tasks", isPresented: $isMenuOpen) {
            Button("Delete all closed tasks…", systemImage: "trash", role: .destructive, action: onDeleteAll)
        } label: {
            Image(systemName: "ellipsis")
                .font(Stanford.ui(12, weight: .semibold))
                .foregroundStyle(Stanford.textSecondary)
                .frame(width: 24, height: 20)
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .opacity(isHovered || isMenuOpen ? 1 : 0)
        .help("More actions")
        .accessibilityLabel("More actions for closed tasks")
    }
}

/// A view of its own, so that a card which moves over the columns runs this and
/// not the cards of the column.
private struct KanbanPageLaneSurface: View {
    let drag: KanbanPageDrag
    let category: KanbanCategory

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let isTarget = drag.target == .category(category)
        let shape = RoundedRectangle(cornerRadius: Stanford.radiusLarge, style: .continuous)
        // On the white sheet a column is its title and its cards. It shows its
        // place while a card is over it.
        shape
            .fill(isTarget ? Stanford.workspaceAccent.opacity(0.08) : .clear)
            .overlay {
                shape.strokeBorder(isTarget ? Stanford.workspaceAccent : .clear, lineWidth: Stanford.strokeFocusWidth)
            }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: isTarget)
    }
}

/// The state of "Older than a week" and what its rows do.
struct KanbanPageFold {
    let isOpen: Bool
    /// What the last "Close all" did, until the person closes something else.
    let note: KanbanCloseNote?
    let onToggle: () -> Void
    /// Nil when this board cannot close many tasks.
    let onCloseAll: (() -> Void)?
    let onUndo: () -> Void
}

private struct KanbanPageFoldRow: View {
    let fold: KanbanPageFold
    let count: Int

    var body: some View {
        HStack(spacing: 8) {
            Button(action: fold.onToggle) {
                HStack(spacing: 7) {
                    Image(systemName: fold.isOpen ? "chevron.down" : "chevron.right")
                        .font(Stanford.ui(10, weight: .semibold))
                        .frame(width: 12)
                    Text("Older than a week")
                        .font(Stanford.ui(13, weight: .medium))
                    Text("\(count)")
                        .font(Stanford.ui(13))
                        .foregroundStyle(Stanford.textSecondary)
                        .monospacedDigit()
                    Spacer(minLength: 0)
                }
                .foregroundStyle(Stanford.black)
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Older than a week, \(count) \(count == 1 ? "task" : "tasks")")
            .accessibilityValue(fold.isOpen ? "Expanded" : "Collapsed")
            .accessibilityAddTraits(.isButton)
            .accessibilityAction(.default, fold.onToggle)

            if fold.isOpen, let onCloseAll = fold.onCloseAll {
                WorkspacePageVerb("Close all", action: onCloseAll)
                    .help(count == 1
                        ? "Close this task. You can reopen it."
                        : "Close these \(count) tasks. You can reopen any of them.")
            }
        }
        .padding(.horizontal, 4)
        .frame(height: 32)
    }
}

private struct KanbanPageNoteRow: View {
    let note: KanbanCloseNote
    let onUndo: () -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(note.text)
                .font(Stanford.ui(13))
                .foregroundStyle(Stanford.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            WorkspacePageVerb("Undo", action: onUndo)
                .help("Open these tasks again")
        }
        .padding(.horizontal, 4)
        .frame(maxWidth: .infinity, minHeight: 32, alignment: .leading)
    }
}
