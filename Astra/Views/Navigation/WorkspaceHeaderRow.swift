import SwiftUI

/// The only row above the content. Outside a task it names the workspace and
/// holds its pages; with a task open it says where the task is and what the
/// person can do with it.
///
/// Its lists are popovers and not overlays. A popover has a window of its own,
/// so the row, a web page or a terminal below cannot clip or cover it, the
/// keyboard goes back to where it was when it closes, and Escape and a click
/// outside close it without a layer over the whole window.
struct WorkspaceHeaderRow<TaskMenu: View, TaskControls: View, Trailing: View>: View {
    let model: WorkspaceHeaderModel
    let actions: WorkspaceHeaderActions
    /// The menu of the open task, beside its name. It receives the action that
    /// starts a rename, or nil when the task cannot be renamed.
    @ViewBuilder let taskMenu: (_ renameTask: (() -> Void)?) -> TaskMenu
    /// What else the open task shows here, such as its diagnostics.
    @ViewBuilder let taskControls: () -> TaskControls
    /// The buttons at the end of the row, such as the shelf's.
    @ViewBuilder let trailing: () -> Trailing

    @State private var openPanel: WorkspaceHeaderPanel?
    /// Made on the click that opens the list, so it is sorted once. It stays
    /// after that: the popover still draws it while it closes.
    @State private var taskList = WorkspaceTaskPickerState(entries: [], openTaskID: nil)
    @State private var isRenamingTask = false
    @State private var taskNameDraft = ""
    @State private var relay = WorkspaceHeaderRelay()

    var body: some View {
        let _ = relay.update(actions: actions, toggle: toggle, beginRenamingTask: beginRenamingTask)
        // The slots stay outside the fitted part: it builds every step, and a
        // popover or a state inside a slot must survive a change of step.
        HStack(spacing: 0) {
            WorkspaceHeaderFittedRow(model: model, openPanel: openPanel, offers: .init(actions), relay: relay)
                .equatable()
                .frame(maxWidth: .infinity, alignment: .leading)
                .overlayPreferenceValue(WorkspaceHeaderMoreMenuPlace.Key.self, placedTaskMenu)
            slots
        }
        .padding(.leading, 10)
        .padding(.trailing, 14)
        .frame(height: WorkspacePageLayout.headerHeight)
        // Over the color and under the buttons: what is left of the row moves
        // the window, as its title bar would.
        .background { WorkspaceShellDragArea() }
        .background { if model.openTask == nil, model.openRoutine != nil { backToRoutines } }
        .backgroundPreferenceValue(WorkspaceHeaderPanel.Anchors.self, panels)
        .workspaceFrameRow()
        .onChange(of: PanelOwner(
            workspaceID: model.workspaceID, taskID: model.openTask?.id, routine: model.openRoutine.map { $0.id }
        )) {
            // A list left open would come back by itself with the next task.
            openPanel = nil
            isRenamingTask = false
        }
        .appAlert(isPresented: $isRenamingTask) {
            AppAlert(
                "Rename task", "Enter a new name for this task.", field: .init(name: "Task name", text: $taskNameDraft)
            ) {
                AppAlertButton.cancel
                AppAlertButton("Rename", action: saveTaskName)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Workspace header")
    }

    private struct PanelOwner: Equatable {
        let workspaceID: UUID
        let taskID: WorkspaceHeaderTask.ID?
        /// The inner nil is a new routine.
        let routine: UUID??
    }

    /// ⌘[ for the crumb "Routines". The fitted part builds the crumb once for
    /// each step, and the key must have one owner.
    private var backToRoutines: some View {
        Button { actions.openSection(.routines) } label: { Color.clear.frame(width: 0, height: 0) }
            .buttonStyle(.plain)
            .keyboardShortcut("[", modifiers: .command)
            .opacity(0)
            .accessibilityHidden(true)
    }

    private func placedTaskMenu(_ place: Anchor<CGRect>?) -> some View {
        GeometryReader { proxy in
            if let place {
                taskMenu(actions.renameTask == nil ? nil : beginRenamingTask)
                    .position(x: proxy[place].midX, y: proxy[place].midY)
            }
        }
    }

    private var slots: some View {
        HStack(spacing: 4) {
            if model.openTask != nil { taskControls() }
            trailing()
        }
        .fixedSize(horizontal: true, vertical: false)
        .padding(.leading, 6)
    }

    // MARK: Lists

    /// A closure of what it needs and not a method: see `WorkspaceHeaderRelay`.
    private var toggle: (WorkspaceHeaderPanel) -> Void {
        return { [
            weak relay = relay, actions = actions, openTaskID = model.openTask?.id,
            openPanel = $openPanel, taskList = $taskList
        ] panel in
            guard let relay, !relay.clicks.hasClosed(panel) else { return }
            guard openPanel.wrappedValue != panel else {
                openPanel.wrappedValue = nil
                return
            }
            if panel == .tasks {
                taskList.wrappedValue = WorkspaceTaskPickerState(
                    entries: actions.taskPickerEntries(), openTaskID: openTaskID
                )
            }
            openPanel.wrappedValue = panel
        }
    }

    /// One popover for each name, hung from its frame. It is not part of a
    /// step, so it stays open when the window gets narrower.
    private func panels(_ anchors: [WorkspaceHeaderPanel: Anchor<CGRect>]) -> some View {
        GeometryReader { proxy in
            if let anchor = anchors[.sections] {
                hook(.sections, at: proxy[anchor])
                    .popover(isPresented: isPresented(.sections), arrowEdge: .bottom) {
                        WorkspaceSectionPicker(
                            items: model.pickerItems,
                            selection: model.pickerSelection,
                            onOpen: { section in
                                openPanel = nil
                                actions.openSection(section)
                            },
                            onClose: { openPanel = nil }
                        )
                        .menuSurface()
                    }
                    .position(x: proxy[anchor].midX, y: proxy[anchor].midY)
            }
            if let anchor = anchors[.tasks] {
                hook(.tasks, at: proxy[anchor])
                    .popover(isPresented: isPresented(.tasks), arrowEdge: .bottom) { taskPicker.menuSurface() }
                    .position(x: proxy[anchor].midX, y: proxy[anchor].midY)
            }
        }
    }

    private func hook(_ panel: WorkspaceHeaderPanel, at frame: CGRect) -> some View {
        Color.clear
            .frame(width: frame.width, height: frame.height)
            .onDisappear {
                // The page menu becomes tabs in a wider window. Its list must
                // not come back by itself when the window is narrow again.
                if openPanel == panel { openPanel = nil }
            }
    }

    private var taskPicker: some View {
        WorkspaceTaskPicker(
            workspaceName: model.workspaceName,
            initialState: taskList,
            onOpenTask: { id in
                openPanel = nil
                if id != model.openTask?.id { actions.openTask(id) }
            },
            onShowBoard: {
                openPanel = nil
                actions.openSection(.tasks)
            },
            onClose: { openPanel = nil }
        )
    }

    private func isPresented(_ panel: WorkspaceHeaderPanel) -> Binding<Bool> {
        Binding(
            get: { openPanel == panel },
            set: { isPresented in
                guard !isPresented, openPanel == panel else { return }
                relay.clicks.closedByItself(panel, at: ProcessInfo.processInfo.systemUptime)
                openPanel = nil
            }
        )
    }

    // MARK: Rename

    /// A closure too, for the same reason as `toggle`.
    private var beginRenamingTask: () -> Void {
        return { [title = model.openTask?.title, draft = $taskNameDraft, isRenaming = $isRenamingTask] in
            guard let title else { return }
            draft.wrappedValue = title
            isRenaming.wrappedValue = true
        }
    }

    private func saveTaskName() {
        guard let task = model.openTask,
              let title = WorkspaceHeaderTask.renamed(from: task.title, to: taskNameDraft) else { return }
        actions.renameTask?(title)
    }
}

extension WorkspaceHeaderRow where TaskMenu == EmptyView, TaskControls == EmptyView, Trailing == EmptyView {
    init(model: WorkspaceHeaderModel, actions: WorkspaceHeaderActions) {
        self.init(
            model: model, actions: actions,
            taskMenu: { _ in EmptyView() }, taskControls: { EmptyView() }, trailing: { EmptyView() }
        )
    }
}
