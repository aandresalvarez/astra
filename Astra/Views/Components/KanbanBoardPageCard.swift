import SwiftUI
import ASTRAModels

/// What a person can do with a card of the page.
struct KanbanPageActions {
    let open: (AgentTask) -> Void
    let togglePin: (AgentTask) -> Void
    let moveTargets: (AgentTask) -> [KanbanCategory]
    let move: (AgentTask, KanbanCategory) -> Void
    let askToDelete: (AgentTask) -> Void
    let rename: (AgentTask) -> Void
    /// A card of an archived workspace opens, and that is all.
    var isReadOnly = false
}

/// A card and all that happens on it: open, pin, the menus and the drag.
struct KanbanPageCardRow: View {
    let task: AgentTask
    let category: KanbanCategory
    let now: Date
    let waitingText: String?
    let activity: TaskActivityPresentation?
    var stop: CapabilityStop?
    var wait: TaskPageWait?
    let actions: KanbanPageActions
    let drag: KanbanPageDrag
    let dropGeometry: KanbanDropGeometry

    @State private var isHovered = false
    @State private var isMenuOpen = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var isDragged: Bool { drag.card?.task === task }

    var body: some View {
        // The row can outlive its task by one pass.
        if task.isLive { row } else { Color.clear.frame(height: 0) }
    }

    private var row: some View {
        KanbanPageCardView(
            task: task, category: category, now: now,
            waitingText: waitingText, activity: activity, stop: stop, wait: wait, isHovered: isHovered
        )
        .contentShape(Rectangle())
        .onTapGesture { actions.open(task) }
        .recordsKanbanFrame { dropGeometry.taskFrames[task.id] = $0 }
        .highPriorityGesture(dragGesture, including: actions.isReadOnly ? .subviews : .all)
        .appContextMenu { menu }
        .focusable(interactions: .activate)
        .onKeyPress(keys: [.return, .space]) { _ in
            actions.open(task)
            return .handled
        }
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { actions.open(task) }
        .accessibilityActions {
            if !actions.isReadOnly { Button(task.isPinned ? "Unpin" : "Pin", action: togglePin) }
        }
        .overlay(alignment: .bottomTrailing) {
            if category != .done, !actions.isReadOnly {
                TaskPinButton(isPinned: task.isPinned, isRowHovered: isHovered, toggle: togglePin)
                    .padding(.trailing, 6)
                    .padding(.bottom, 5)
            }
        }
        .overlay(alignment: .topTrailing) {
            // The pointer leaves the card for the menu, and the menu hangs on its button.
            if isHovered || isMenuOpen, !isDragged { menuButton }
        }
        .opacity(isDragged ? 0 : 1)
        .onHover { isHovered = $0 }
        .onDisappear {
            isHovered = false
            // A task that starts while its card is held leaves the column, and
            // then no gesture ends the drag.
            if isDragged { drag.end() }
        }
    }

    private var dragGesture: some Gesture {
        DragGesture(minimumDistance: 6, coordinateSpace: .named(kanbanBoardCoordinateSpace))
            .onChanged { value in
                if !isDragged { beginDrag() }
                drag.move(to: value.location, translation: value.translation, over: dropGeometry)
            }
            .onEnded { value in
                guard isDragged else { return }
                drag.move(to: value.location, translation: value.translation, over: dropGeometry)
                let target = drag.target
                withAnimation(reduceMotion ? nil : .snappy(duration: 0.18)) {
                    drag.end()
                }
                switch target {
                case .category(let category): actions.move(task, category)
                case .discard: actions.askToDelete(task)
                case nil: break
                }
            }
    }

    /// The agent owns a running task, so its card stays where it is.
    private func beginDrag() {
        guard task.status != .running, let frame = dropGeometry.taskFrames[task.id] else { return }
        drag.begin(KanbanPageDrag.Card(
            task: task,
            category: category,
            frame: frame,
            destinations: actions.moveTargets(task),
            canDelete: true,
            waitingText: waitingText,
            activity: activity,
            wait: wait
        ))
    }

    private func togglePin() {
        withAnimation(reduceMotion ? nil : .snappy(duration: 0.18)) {
            actions.togglePin(task)
        }
    }

    private var menuButton: some View {
        AppMenu(name: "More actions for \(task.title)", isPresented: $isMenuOpen) {
            menu
        } label: {
            Image(systemName: "ellipsis")
                .font(Stanford.ui(12, weight: .semibold))
                .foregroundStyle(Stanford.textSecondary)
                .frame(width: 24, height: 24)
                .background(Stanford.cardBackground, in: RoundedRectangle(cornerRadius: Stanford.radiusSmall, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: Stanford.radiusSmall, style: .continuous)
                        .strokeBorder(Stanford.borderRest)
                }
        }
        .menuStyle(.borderlessButton)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .padding(.top, 6)
        .padding(.trailing, 6)
        .help("More actions")
        .accessibilityLabel("More actions for \(task.title)")
    }

    @ViewBuilder
    private var menu: some View {
        Button("Open task", systemImage: "arrow.right.circle") { actions.open(task) }
            .menuShortcut(.return, modifiers: [])
        if !actions.isReadOnly { changes }
    }

    @ViewBuilder
    private var changes: some View {
        if category != .done {
            Button(task.isPinned ? "Unpin" : "Pin", systemImage: task.isPinned ? "pin.slash" : "pin", action: togglePin)
        }
        let targets = actions.moveTargets(task)
        if !targets.isEmpty {
            MenuDivider()
            ForEach(targets) { target in
                Button(Self.moveTitle(for: target), systemImage: Self.moveSymbol(for: target)) {
                    actions.move(task, target)
                }
                .menuShortcut(target.keyboardMoveShortcut, modifiers: [.command])
            }
        }
        // The column that a card moves to says closed and open.
        WorkspaceListTaskMenuItems(
            task: { task }, leavingOut: [.pin, .unpin, .close, .reopen], rename: actions.rename
        )
        MenuDivider()
        Button("Delete task…", systemImage: "trash", role: .destructive) { actions.askToDelete(task) }
            .menuShortcut(.delete, modifiers: [])
            .disabled(task.status == .running)
    }

    static func moveTitle(for category: KanbanCategory) -> String {
        switch category {
        case .drafts: "Move to drafts"
        case .queued: "Move to queue"
        case .running: "Move to running"
        // Only a closed task can go back to Review.
        case .review: TaskPresentationState.reopenTaskActionTitle
        case .done: TaskPresentationState.closeTaskActionTitle
        }
    }

    private static func moveSymbol(for category: KanbanCategory) -> String {
        switch category {
        case .drafts: "pencil"
        case .queued: "clock"
        case .running: "circle.dotted"
        case .review: "arrow.uturn.backward"
        case .done: "archivebox"
        }
    }
}

/// How a card looks: the title, what the task waits for, and one quiet line.
struct KanbanPageCardView: View {
    let task: AgentTask
    let category: KanbanCategory
    let now: Date
    var waitingText: String?
    var activity: TaskActivityPresentation?
    var stop: CapabilityStop?
    var wait: TaskPageWait?
    var isHovered = false
    var isDragPreview = false

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isWorkspaceArchived) private var isArchived

    private var isClosed: Bool { category == .done }
    private var isNewResult: Bool {
        !isClosed && !isArchived && stop == nil && wait == nil && activity?.waitsForDecision != true
            && KanbanPageContent.isNewResult(task)
    }
    private var title: String { KanbanTaskCardView.displayTitle(for: task.title) }

    var body: some View {
        // A deleted task can be drawn once more before the board leaves it out.
        if task.isLive { card }
    }

    private var card: some View {
        let line = KanbanPageCardLine(
            task: task, category: category, activity: activity, stop: stop, wait: wait, now: now)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                if isNewResult {
                    NewResultDot().alignmentGuide(.firstTextBaseline) { $0[.bottom] + 1 }
                }
                Text(title)
                    .font(Stanford.ui(14, weight: isClosed ? .medium : .semibold))
                    .foregroundStyle(isClosed ? Stanford.textSecondary : Stanford.black)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let waitingText {
                Text(waitingText)
                    .font(Stanford.ui(13))
                    .foregroundStyle(Stanford.black)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .help(waitingText)
            }
            secondLine(line)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(fill, in: RoundedRectangle(cornerRadius: Stanford.radiusMedium, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: Stanford.radiusMedium, style: .continuous)
                .strokeBorder(isHovered ? Color.primary.opacity(Stanford.strokeActive) : Stanford.borderRest)
        }
        .scaleEffect(isDragPreview && !reduceMotion ? 1.02 : 1)
        .shadow(color: .black.opacity(isDragPreview ? 0.22 : 0), radius: isDragPreview ? 18 : 0, y: isDragPreview ? 10 : 0)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spokenLabel(line))
    }

    private func secondLine(_ line: KanbanPageCardLine) -> some View {
        HStack(spacing: 5) {
            if line.isFromRoutine {
                Image(systemName: "repeat").help("From a routine")
                Text(verbatim: "·")
            }
            if let state = isArchived ? line.state?.asRecord : line.state {
                Image(systemName: state.symbolName).foregroundStyle(Self.symbolColor(for: state, status: task.status))
                Text(state.title).foregroundStyle(state.needsPerson ? Stanford.black : Stanford.textSecondary)
                Text(verbatim: "·")
            }
            Text(line.age)
                .monospacedDigit()
                .help(line.date)
        }
        .font(Stanford.ui(12))
        .foregroundStyle(Stanford.textSecondary)
        .lineLimit(1)
        // The pin has its place at the end of this line.
        .padding(.trailing, isClosed ? 0 : 22)
    }

    /// A finished run is the usual case, and stays quiet.
    private static func symbolColor(for state: WorkspaceHeaderTaskState, status: TaskStatus) -> Color {
        status == .completed && state.color == Stanford.completed ? Stanford.textSecondary : state.color
    }

    private var fill: Color {
        isClosed && !isDragPreview ? Color.primary.opacity(isHovered ? 0.05 : 0.025) : Stanford.cardBackground
    }

    private func spokenLabel(_ line: KanbanPageCardLine) -> String {
        var parts = [title]
        if isNewResult { parts.append("New result") }
        parts.append(line.state?.title ?? category.displayTitle)
        if let waitingText { parts.append(waitingText) }
        parts.append(line.age)
        if task.isPinned, !isClosed { parts.append("Pinned") }
        if line.isFromRoutine { parts.append("From a routine") }
        return parts.joined(separator: ", ")
    }
}
