import SwiftData
import SwiftUI
import ASTRAModels

/// What the one-row header of a workspace shows. The scene builds it from
/// lists it already holds; the row itself reads no store.
@MainActor
struct WorkspaceHeaderModel: Equatable {
    var workspaceID: UUID
    var workspaceName: String
    /// What the tile shows, with what a person chose for it.
    var chosenTile: WorkspaceTileLook?
    var isStarred = false
    /// Everything can still be opened from here, and nothing started or changed.
    var isArchived = false
    var sections: [WorkspaceSection] = WorkspaceSection.visible(hasApps: false)
    var selectedSection: WorkspaceSection = .overview
    /// How many tasks, capabilities, routines and apps there are. A page with
    /// no entry, or with none, shows no number.
    var counts: [WorkspaceSection: Int] = [:]
    /// The pages with text the person has not saved.
    var editedSections: Set<WorkspaceSection> = []
    /// The pages with something that needs the person.
    var brokenSections: Set<WorkspaceSection> = []
    var openTask: WorkspaceHeaderTask?
    /// A routine or a new one, in place of the tabs. Never with an open task.
    var openRoutine: WorkspaceHeaderRoutine?
    var isDetailsShown = false

    var tile: WorkspaceTileLook { chosenTile ?? WorkspaceTileLook(name: workspaceName, id: workspaceID) }

    /// Overview and Tasks hold the composer, so a button there would be a
    /// second way to the same field.
    var showsNewTask: Bool { !isArchived && (openTask != nil || !selectedSection.hasComposer) }

    func count(for section: WorkspaceSection) -> Int? {
        switch section {
        case .tasks, .capabilities, .routines, .apps:
            guard let count = counts[section], count > 0 else { return nil }
            return count
        case .overview, .files, .context:
            return nil
        }
    }

    /// The list of pages under the workspace name. From an open task the way
    /// back is the board, so Tasks is named after what it shows.
    var pickerItems: [WorkspaceSectionPickerItem] {
        sections.map { section in
            WorkspaceSectionPickerItem(
                section: section,
                title: section == .tasks && openTask != nil ? "Board" : section.title,
                count: count(for: section),
                isEdited: editedSections.contains(section),
                isBroken: brokenSections.contains(section)
            )
        }
    }

    /// The page that is selected when that list opens. Return in an open task
    /// goes back to the board.
    var pickerSelection: WorkspaceSection { openTask == nil ? selectedSection : .tasks }

    /// What the row gives up in a narrow window.
    var steps: [WorkspaceHeaderStep] {
        openTask == nil && openRoutine != nil
            ? WorkspaceHeaderStep.routine : WorkspaceHeaderStep.steps(isTaskOpen: openTask != nil)
    }
}

/// The open task, as far as the header is concerned.
@MainActor
struct WorkspaceHeaderTask: Equatable, Identifiable {
    /// Imported copies can share the portable `AgentTask.id`; this one is unique.
    let id: PersistentIdentifier
    let title: String
    var state: WorkspaceHeaderTaskState
    let canClose: Bool
    let canReopen: Bool

    init(
        task: AgentTask, activity: TaskActivityPresentation? = nil,
        stop: CapabilityStop? = nil, wait: TaskPageWait? = nil
    ) {
        id = task.persistentModelID
        title = task.title
        state = .resolve(status: task.status, isDone: task.isDone, activity: activity, stop: stop, wait: wait)
        canClose = Self.canClose(status: task.status, isDone: task.isDone, activity: activity)
        canReopen = Self.canReopen(status: task.status, isDone: task.isDone)
    }

    /// Only a finished task in review. One that asks for input still has work
    /// to do, and one with a message that waits is about to run again.
    static func canClose(status: TaskStatus, isDone: Bool, activity: TaskActivityPresentation? = nil) -> Bool {
        KanbanCategory.review.includes(status: status, isDone: isDone)
            && status != .pendingUser
            && (activity?.kind ?? .idle) == .idle
    }

    static func canReopen(status: TaskStatus, isDone: Bool) -> Bool {
        isDone && status != .running
    }

    /// Whether the strip over the composer closes or opens the task. Only where
    /// the row has no button for it, so both never show at once: a task that
    /// asks for input, or one without a workspace, whose row has only its name.
    static func stripTogglesDone(status: TaskStatus, isDone: Bool, isInWorkspace: Bool) -> Bool {
        guard status != .running, status != .draft else { return false }
        guard isInWorkspace else { return true }
        return !canClose(status: status, isDone: isDone) && !canReopen(status: status, isDone: isDone)
    }

    /// The title to save after a rename, or nil when there is nothing to save.
    static func renamed(from title: String, to text: String) -> String? {
        let name = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty || name == title ? nil : name
    }
}

/// The state of a task in the words, icons and colors the board and the
/// sidebar rows already use.
@MainActor
struct WorkspaceHeaderTaskState: Equatable {
    let title: String
    let symbolName: String
    let color: Color
    /// The whole reason, for the tooltip.
    var detail: String
    /// Whether the words are for the person, and not only a record.
    var needsPerson = false

    /// The same words in an archived workspace: what the task ended with, and
    /// not something to do now.
    var asRecord: WorkspaceHeaderTaskState {
        guard needsPerson else { return self }
        return WorkspaceHeaderTaskState(title, symbolName, Stanford.textSecondary, detail: detail)
    }

    private init(
        _ title: String, _ symbolName: String, _ color: Color,
        detail: String? = nil, needsPerson: Bool = false
    ) {
        self.title = title
        self.symbolName = symbolName
        self.color = color
        self.detail = detail ?? title
        self.needsPerson = needsPerson
    }

    /// - Parameters:
    ///   - stop: why the task failed, when a capability is the reason.
    ///   - wait: what `TaskPageWaits` says about the task.
    static func resolve(
        status: TaskStatus,
        isDone: Bool,
        activity: TaskActivityPresentation? = nil,
        stop: CapabilityStop? = nil,
        wait: TaskPageWait? = nil
    ) -> WorkspaceHeaderTaskState {
        // Before the run: it goes nowhere until the person was at the page.
        if let wait { return waiting(wait) }
        // Work that goes on, or waits to, says more than the last outcome.
        if let activity {
            switch activity.kind {
            case .idle:
                break
            case .running:
                // The agent can ask in the middle of its run, and then the run
                // stands still until the person answers.
                if status == .pendingUser, !isDone { break }
                return running
            case .waitingForWorker, .waitingForResource:
                return WorkspaceHeaderTaskState(
                    activity.dockTitle ?? KanbanCategory.queued.displayTitle,
                    activity.sidebarSystemImage ?? "clock",
                    Stanford.poppy,
                    detail: activity.sidebarDescription
                )
            case .starting:
                return WorkspaceHeaderTaskState(
                    activity.sidebarDescription ?? "Starting",
                    activity.sidebarSystemImage ?? "play.circle",
                    Stanford.running
                )
            }
        }
        if status == .running { return running }
        if isDone {
            return WorkspaceHeaderTaskState(
                TaskPresentationState.closedColumnTitle, "checkmark.circle.fill", Stanford.textTertiary
            )
        }
        if status == .failed, let stop { return stopped(stop) }
        let outcome = KanbanTaskCardView.outcomeLabel(for: status)
        switch status {
        case .draft:
            return WorkspaceHeaderTaskState("Draft", "pencil", Stanford.textSecondary)
        case .queued:
            return WorkspaceHeaderTaskState(KanbanCategory.queued.displayTitle, "clock", Stanford.textSecondary)
        case .running:
            return running
        case .pendingUser:
            return WorkspaceHeaderTaskState(
                outcome ?? "Needs input", "person.crop.circle", Stanford.pendingUser, needsPerson: true
            )
        case .completed:
            return WorkspaceHeaderTaskState(outcome ?? "Run finished", "checkmark.circle", Stanford.completed)
        case .failed:
            return WorkspaceHeaderTaskState(outcome ?? "Run failed", "exclamationmark.triangle", Stanford.failed)
        case .budgetExceeded:
            return WorkspaceHeaderTaskState(outcome ?? "Budget hit", "exclamationmark.triangle", Stanford.poppy)
        case .cancelled:
            return WorkspaceHeaderTaskState(outcome ?? "Cancelled", "minus.circle", Stanford.textSecondary)
        }
    }

    /// A task that waits for the repair of a capability, or after it for the
    /// person who resumes it.
    static func stopped(_ stop: CapabilityStop) -> WorkspaceHeaderTaskState {
        WorkspaceHeaderTaskState(
            stop.stateText, "person.crop.circle", Stanford.pendingUser,
            detail: stop.sentence, needsPerson: true
        )
    }

    /// A task that waits for the person at its page.
    static func waiting(_ wait: TaskPageWait) -> WorkspaceHeaderTaskState {
        WorkspaceHeaderTaskState(
            KanbanTaskCardView.outcomeLabel(for: .pendingUser) ?? "Needs input",
            "person.crop.circle", Stanford.pendingUser,
            detail: TaskPageWords.waiting(wait), needsPerson: true
        )
    }

    /// A still mark. The conversation below shows the movement.
    private static let running = WorkspaceHeaderTaskState(
        KanbanCategory.running.displayTitle, "circle.dotted", Stanford.running
    )
}

/// What the header can do. An action that is nil is not offered.
@MainActor
struct WorkspaceHeaderActions {
    var openSection: (WorkspaceSection) -> Void
    var newTask: () -> Void

    // The menu under the name of the workspace.
    /// Only for a workspace whose tabs do not have the Apps page.
    var openApps: (() -> Void)?
    var renameWorkspace: (() -> Void)?
    var editWorkspaceDetails: (() -> Void)?
    var toggleWorkspaceStar: (() -> Void)?
    var openWorkspaceFolder: (() -> Void)?
    var archiveWorkspace: (() -> Void)?
    /// These two only for an archived workspace.
    var restoreWorkspace: (() -> Void)?
    var deleteWorkspaceForever: (() -> Void)?

    // The open task.
    /// Called once, when the list opens.
    var taskPickerEntries: () -> [WorkspaceTaskPickerEntry] = { [] }
    var openTask: (PersistentIdentifier) -> Void = { _ in }
    /// Closes the task, or reopens a closed one.
    var toggleTaskDone: (() -> Void)?
    /// Receives the new title, already trimmed.
    var renameTask: ((String) -> Void)?
    var toggleDetails: (() -> Void)?

    /// Runs the open routine once.
    var runRoutine: (() -> Void)?

    var hasWorkspaceMenu: Bool { !WorkspaceHeaderOffers(self).isDisjoint(with: .workspaceMenu) }
}

/// What the row gives up when the window is narrow, one step at a time. The
/// row takes the first step that fits. No step gives up a button: only its
/// words.
struct WorkspaceHeaderStep: Equatable, Identifiable {
    let id: Int
    var showsCounts = false
    /// The width the workspace name must get before the row takes the next
    /// step. It grows from there into any room that is left. Nil puts the tile
    /// in the place of the name.
    var workspaceNameWidth: CGFloat?
    /// The same for the name of the open task or routine.
    var taskTitleWidth: CGFloat = 0
    /// The words of New task, Details and Run now.
    var showsButtonWords = true
    /// The words of the state, and of Close task or Reopen task.
    var showsStateWords = true
    /// The icon of the state.
    var showsState = true
    /// Tabs, or one menu that names the current page.
    var showsTabs = true

    /// Without an open task: the counts, a long name, the words of the
    /// button, and last the tabs.
    static let sections: [WorkspaceHeaderStep] = [
        WorkspaceHeaderStep(id: 0, showsCounts: true, workspaceNameWidth: 320),
        WorkspaceHeaderStep(id: 1, workspaceNameWidth: 320),
        WorkspaceHeaderStep(id: 2, workspaceNameWidth: 96),
        WorkspaceHeaderStep(id: 3, workspaceNameWidth: 96, showsButtonWords: false),
        WorkspaceHeaderStep(id: 4, workspaceNameWidth: 72, showsButtonWords: false, showsTabs: false)
    ]

    /// With an open task: long names, the words of the buttons, the name of the
    /// workspace, and last the icon of the state. The last one is for a window
    /// at its smallest with the names of the bar and the shelf both open.
    static let task: [WorkspaceHeaderStep] = [
        WorkspaceHeaderStep(id: 0, workspaceNameWidth: 200, taskTitleWidth: 320),
        WorkspaceHeaderStep(id: 1, workspaceNameWidth: 96, taskTitleWidth: 180),
        WorkspaceHeaderStep(id: 2, workspaceNameWidth: 96, taskTitleWidth: 140, showsButtonWords: false),
        WorkspaceHeaderStep(
            id: 3, workspaceNameWidth: 96, taskTitleWidth: 120, showsButtonWords: false, showsStateWords: false
        ),
        WorkspaceHeaderStep(
            id: 4, workspaceNameWidth: nil, taskTitleWidth: 56, showsButtonWords: false, showsStateWords: false
        ),
        WorkspaceHeaderStep(
            id: 5, workspaceNameWidth: nil, taskTitleWidth: 40, showsButtonWords: false, showsStateWords: false,
            showsState: false
        )
    ]

    /// With the page of a routine: long names, the words of the buttons, and
    /// last the name of the workspace. The name of the routine never goes away.
    static let routine: [WorkspaceHeaderStep] = [
        WorkspaceHeaderStep(id: 0, workspaceNameWidth: 200, taskTitleWidth: 320),
        WorkspaceHeaderStep(id: 1, workspaceNameWidth: 96, taskTitleWidth: 180),
        WorkspaceHeaderStep(id: 2, workspaceNameWidth: 96, taskTitleWidth: 140, showsButtonWords: false),
        WorkspaceHeaderStep(id: 3, workspaceNameWidth: nil, taskTitleWidth: 56, showsButtonWords: false)
    ]

    static func steps(isTaskOpen: Bool) -> [WorkspaceHeaderStep] { isTaskOpen ? task : sections }
}
