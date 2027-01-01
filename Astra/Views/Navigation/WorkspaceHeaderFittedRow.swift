import SwiftUI

/// The part of the header row that depends on the width: names, tabs, state and
/// buttons.
///
/// `ViewThatFits` builds every step to find the one that fits, and the scene
/// runs the row's body for reasons that change nothing here: a key typed in the
/// open task sends its controls again. So this part is compared before it is
/// built. Only what it draws takes part in that; the closures come from `relay`,
/// which always has the newest ones.
struct WorkspaceHeaderFittedRow: View, Equatable {
    let model: WorkspaceHeaderModel
    let openPanel: WorkspaceHeaderPanel?
    let offers: WorkspaceHeaderOffers
    let relay: WorkspaceHeaderRelay

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.model == rhs.model && lhs.openPanel == rhs.openPanel
            && lhs.offers == rhs.offers && lhs.relay === rhs.relay
    }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            ForEach(model.steps) { step in
                if let task = model.openTask {
                    taskRow(task, step)
                } else if let routine = model.openRoutine {
                    routineRow(routine, step)
                } else {
                    sectionsRow(step)
                }
            }
        }
    }

    // MARK: Without an open task

    private func sectionsRow(_ step: WorkspaceHeaderStep) -> some View {
        HStack(spacing: 0) {
            HStack(spacing: 9) {
                // Only names, not buttons: a click on them reaches the row
                // behind, which moves the window.
                WorkspaceTile(look: model.tile, size: 26)
                    .allowsHitTesting(false)
                if let width = step.workspaceNameWidth {
                    name(model.workspaceName, font: Stanford.heading(18), minimumWidth: width)
                        .foregroundStyle(Stanford.black)
                        .accessibilityAddTraits(.isHeader)
                        .allowsHitTesting(false)
                }
                if !offers.isDisjoint(with: .workspaceMenu) { workspaceMenu }
            }
            .help(model.workspaceName)
            .layoutPriority(1)
            Divider()
                .frame(height: 20)
                .padding(.horizontal, 10)
            if step.showsTabs {
                HStack(spacing: 0) {
                    ForEach(model.sections) { section in tab(section, step) }
                }
                .accessibilityElement(children: .contain)
                .accessibilityLabel("Pages of this workspace")
            } else {
                currentPageMenu
            }
            Spacer(minLength: 8)
            if model.showsNewTask { newTaskButton(step) }
        }
    }

    private var workspaceMenu: some View {
        Menu {
            if offers.contains(.restoreWorkspace) {
                Button(WorkspaceArchiveWords.restore, systemImage: WorkspaceArchiveWords.restoreSymbol) {
                    relay.actions.restoreWorkspace?()
                }
            }
            if offers.contains(.openApps) {
                Button(WorkspaceSection.apps.title, systemImage: WorkspaceSection.apps.symbolName) {
                    relay.actions.openApps?()
                }
                Divider()
            }
            if offers.contains(.renameWorkspace) {
                Button("Rename…", systemImage: "pencil") { relay.actions.renameWorkspace?() }
            }
            if offers.contains(.editWorkspaceDetails) {
                Button("Edit details…", systemImage: "gearshape") { relay.actions.editWorkspaceDetails?() }
            }
            if offers.contains(.toggleWorkspaceStar) {
                Button(
                    model.isStarred ? "Unstar workspace" : "Star workspace",
                    systemImage: model.isStarred ? "star.slash" : "star"
                ) { relay.actions.toggleWorkspaceStar?() }
            }
            if offers.contains(.openWorkspaceFolder) {
                Button(model.isArchived ? "Open in Finder" : "Open folder in Finder", systemImage: "folder") {
                    relay.actions.openWorkspaceFolder?()
                }
            }
            if offers.contains(.archiveWorkspace) {
                Divider()
                Button(WorkspaceArchiveWords.archiveWorkspace, systemImage: WorkspaceArchiveWords.archiveSymbol) {
                    relay.actions.archiveWorkspace?()
                }
            }
            if offers.contains(.deleteWorkspaceForever) {
                Divider()
                Button(
                    WorkspaceArchiveWords.askToDeleteForever, systemImage: WorkspaceArchiveWords.deleteSymbol,
                    role: .destructive
                ) { relay.actions.deleteWorkspaceForever?() }
            }
        } label: {
            Image(systemName: "ellipsis").font(Stanford.ui(13, weight: .semibold))
        }
        .menuStyle(.button)
        .buttonStyle(.borderless)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Workspace options")
        .accessibilityLabel("Workspace options")
    }

    private func tab(_ section: WorkspaceSection, _ step: WorkspaceHeaderStep) -> some View {
        let isSelected = section == model.selectedSection
        let count = model.count(for: section)
        let isEdited = model.editedSections.contains(section)
        let isBroken = model.brokenSections.contains(section)
        return Button { relay.actions.openSection(section) } label: {
            HStack(spacing: 5) {
                Text(section.title)
                    .font(Stanford.ui(14, weight: isSelected ? .semibold : .medium))
                if step.showsCounts, let count {
                    Text("\(count)")
                        .font(Stanford.ui(12))
                        .monospacedDigit()
                        .foregroundStyle(isSelected ? Stanford.interactive : Stanford.textSecondary)
                }
                if isEdited { WorkspaceSectionEditedMark(showsWord: step.showsCounts) }
                if isBroken { CapabilityRepairMarkView() }
            }
            .fixedSize()
            .foregroundStyle(isSelected ? Stanford.interactive : Stanford.textSecondary)
            .padding(.horizontal, step.showsCounts ? 11 : 9)
            .frame(height: WorkspacePageLayout.headerHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(isSelected ? Stanford.interactive : .clear)
                .frame(height: 2)
        }
        .accessibilityLabel(section.title)
        .accessibilityValue(isBroken ? CapabilityRepairMarkView.help
            : isEdited ? WorkspaceSectionEditedMark.title : count.map { "\($0)" } ?? "")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var currentPageMenu: some View {
        WorkspaceHeaderCrumb(
            isOpen: openPanel == .sections,
            help: "Go to another page",
            accessibilityLabel: "Page: \(model.selectedSection.title)",
            onPress: { relay.clicks.pressed(at: $0) },
            action: { relay.toggle(.sections) },
            label: {
                Text(model.selectedSection.title)
                    .font(Stanford.ui(14, weight: .semibold))
                    .foregroundStyle(Stanford.black)
                if !model.editedSections.isEmpty { WorkspaceSectionEditedMark(showsWord: false) }
                if !model.brokenSections.isEmpty { CapabilityRepairMarkView() }
            }
        )
        .fixedSize()
        .opensWorkspaceHeaderPanel(.sections)
    }

    // MARK: With an open task

    private func taskRow(_ task: WorkspaceHeaderTask, _ step: WorkspaceHeaderStep) -> some View {
        HStack(spacing: 4) {
            workspaceCrumb(step)
            slash
            WorkspaceHeaderCrumb(
                isOpen: openPanel == .tasks,
                help: "\(task.title)\nGo to another task",
                accessibilityLabel: "Task: \(task.title)",
                onPress: { relay.clicks.pressed(at: $0) },
                action: { relay.toggle(.tasks) },
                label: {
                    name(task.title, font: Stanford.heading(17), minimumWidth: step.taskTitleWidth)
                        .foregroundStyle(Stanford.black)
                }
            )
            .contextMenu {
                if offers.contains(.renameTask) {
                    Button("Rename…", systemImage: "pencil") { relay.beginRenamingTask() }
                }
            }
            .opensWorkspaceHeaderPanel(.tasks)
            .layoutPriority(2)
            if step.showsState {
                WorkspaceHeaderStateLabel(state: task.state, showsTitle: step.showsStateWords)
                    .padding(.leading, step.showsStateWords ? 6 : 2)
            }
            Spacer(minLength: 8)
            taskButtons(task, step)
        }
    }

    private func taskButtons(_ task: WorkspaceHeaderTask, _ step: WorkspaceHeaderStep) -> some View {
        HStack(spacing: step.showsStateWords ? 8 : 6) {
            if offers.contains(.toggleTaskDone) {
                let toggleDone = { relay.actions.toggleTaskDone?() ?? () }
                if task.canReopen {
                    WorkspaceHeaderButton(
                        title: TaskPresentationState.reopenTaskActionTitle,
                        systemImage: "arrow.uturn.backward",
                        style: .bordered,
                        showsTitle: step.showsStateWords,
                        showsIconWithTitle: false,
                        help: "Reopen this task to continue working",
                        action: toggleDone
                    )
                } else if task.canClose {
                    WorkspaceHeaderButton(
                        title: TaskPresentationState.closeTaskActionTitle,
                        systemImage: "checkmark",
                        style: .bordered,
                        showsTitle: step.showsStateWords,
                        showsIconWithTitle: false,
                        help: "Close this task. You can reopen it.",
                        action: toggleDone
                    )
                }
            }
            if model.showsNewTask { newTaskButton(step) }
            if offers.contains(.toggleDetails) {
                WorkspaceHeaderButton(
                    title: "Details",
                    systemImage: "info.circle",
                    style: .quiet(isOn: model.isDetailsShown),
                    showsTitle: step.showsButtonWords,
                    help: model.isDetailsShown ? "Hide the task details" : "Show the task details",
                    action: { relay.actions.toggleDetails?() }
                )
            }
        }
    }

    // MARK: With the page of a routine

    private func routineRow(_ routine: WorkspaceHeaderRoutine, _ step: WorkspaceHeaderStep) -> some View {
        HStack(spacing: 4) {
            workspaceCrumb(step)
            slash
            WorkspaceHeaderLinkCrumb(
                title: WorkspaceSection.routines.title, help: "See every routine of \(model.workspaceName) (⌘[)"
            ) { relay.actions.openSection(.routines) }
            slash
            // Only a name: a click on it reaches the row behind, which moves
            // the window.
            name(routine.title, font: Stanford.heading(17), minimumWidth: step.taskTitleWidth)
                .foregroundStyle(Stanford.black)
                .padding(.horizontal, 7)
                .accessibilityAddTraits(.isHeader)
                .allowsHitTesting(false)
                .layoutPriority(2)
            Spacer(minLength: 8)
            HStack(spacing: 8) {
                if let runNow = routine.runNow, offers.contains(.runRoutine) {
                    WorkspaceHeaderButton(
                        title: runNow.title,
                        systemImage: runNow.symbolName,
                        style: .bordered,
                        showsTitle: step.showsButtonWords,
                        showsIconWithTitle: runNow != .running,
                        help: runNow.help,
                        action: { relay.actions.runRoutine?() }
                    )
                    .disabled(runNow != .ready)
                }
                if model.showsNewTask { newTaskButton(step) }
            }
        }
    }

    // MARK: Shared

    private func workspaceCrumb(_ step: WorkspaceHeaderStep) -> some View {
        WorkspaceHeaderCrumb(
            isOpen: openPanel == .sections,
            help: "Go to another page of \(model.workspaceName)",
            accessibilityLabel: "Workspace: \(model.workspaceName)",
            onPress: { relay.clicks.pressed(at: $0) },
            action: { relay.toggle(.sections) },
            label: {
                WorkspaceTile(look: model.tile, size: 26)
                if let width = step.workspaceNameWidth {
                    name(model.workspaceName, font: Stanford.ui(14, weight: .medium), minimumWidth: width)
                        .foregroundStyle(Stanford.textSecondary)
                }
            }
        )
        .opensWorkspaceHeaderPanel(.sections)
        .layoutPriority(1)
    }

    private var slash: some View {
        Text("/")
            .font(Stanford.ui(15))
            .foregroundStyle(Stanford.textTertiary)
            .fixedSize()
            .accessibilityHidden(true)
    }

    private func newTaskButton(_ step: WorkspaceHeaderStep) -> some View {
        WorkspaceHeaderButton(
            title: "New task",
            systemImage: "square.and.pencil",
            style: .primary,
            showsTitle: step.showsButtonWords,
            help: "New task in \(model.workspaceName) (⌘N)",
            action: { relay.actions.newTask() }
        )
    }

    private func name(_ text: String, font: Font, minimumWidth: CGFloat) -> some View {
        WorkspaceHeaderNameLayout(minimumWidth: Stanford.scaled(minimumWidth)) {
            Text(text)
                .font(font)
                .lineLimit(1)
                .truncationMode(.tail)
        }
    }
}

/// The newest closures of the row, for a part that is not built again when only
/// a closure changes.
///
/// It lives in the state of the row. A closure here that captures the row, as a
/// method of it does, holds that state and with it this object, so a closed
/// window would keep the row, its models and its actions for good.
@MainActor
final class WorkspaceHeaderRelay {
    private(set) var actions = WorkspaceHeaderActions(openSection: { _ in }, newTask: {})
    private(set) var toggle: (WorkspaceHeaderPanel) -> Void = { _ in }
    private(set) var beginRenamingTask: () -> Void = {}
    var clicks = WorkspaceHeaderPanelClicks()

    func update(
        actions: WorkspaceHeaderActions,
        toggle: @escaping (WorkspaceHeaderPanel) -> Void,
        beginRenamingTask: @escaping () -> Void
    ) {
        self.actions = actions
        self.toggle = toggle
        self.beginRenamingTask = beginRenamingTask
    }
}

/// Which of the optional actions the row offers.
struct WorkspaceHeaderOffers: OptionSet {
    let rawValue: Int

    static let openApps = WorkspaceHeaderOffers(rawValue: 1 << 0)
    static let renameWorkspace = WorkspaceHeaderOffers(rawValue: 1 << 1)
    static let editWorkspaceDetails = WorkspaceHeaderOffers(rawValue: 1 << 2)
    static let toggleWorkspaceStar = WorkspaceHeaderOffers(rawValue: 1 << 3)
    static let openWorkspaceFolder = WorkspaceHeaderOffers(rawValue: 1 << 4)
    static let archiveWorkspace = WorkspaceHeaderOffers(rawValue: 1 << 5)
    static let toggleTaskDone = WorkspaceHeaderOffers(rawValue: 1 << 6)
    static let renameTask = WorkspaceHeaderOffers(rawValue: 1 << 7)
    static let toggleDetails = WorkspaceHeaderOffers(rawValue: 1 << 8)
    static let restoreWorkspace = WorkspaceHeaderOffers(rawValue: 1 << 9)
    static let deleteWorkspaceForever = WorkspaceHeaderOffers(rawValue: 1 << 10)
    static let runRoutine = WorkspaceHeaderOffers(rawValue: 1 << 11)

    /// The "…" menu shows when it has anything to offer.
    static let workspaceMenu: WorkspaceHeaderOffers = [
        .openApps, .renameWorkspace, .editWorkspaceDetails, .toggleWorkspaceStar, .openWorkspaceFolder,
        .archiveWorkspace, .restoreWorkspace, .deleteWorkspaceForever
    ]
}

extension WorkspaceHeaderOffers {
    @MainActor
    init(_ actions: WorkspaceHeaderActions) {
        self = []
        if actions.openApps != nil { insert(.openApps) }
        if actions.renameWorkspace != nil { insert(.renameWorkspace) }
        if actions.editWorkspaceDetails != nil { insert(.editWorkspaceDetails) }
        if actions.toggleWorkspaceStar != nil { insert(.toggleWorkspaceStar) }
        if actions.openWorkspaceFolder != nil { insert(.openWorkspaceFolder) }
        if actions.archiveWorkspace != nil { insert(.archiveWorkspace) }
        if actions.restoreWorkspace != nil { insert(.restoreWorkspace) }
        if actions.deleteWorkspaceForever != nil { insert(.deleteWorkspaceForever) }
        if actions.toggleTaskDone != nil { insert(.toggleTaskDone) }
        if actions.renameTask != nil { insert(.renameTask) }
        if actions.toggleDetails != nil { insert(.toggleDetails) }
        if actions.runRoutine != nil { insert(.runRoutine) }
    }
}
