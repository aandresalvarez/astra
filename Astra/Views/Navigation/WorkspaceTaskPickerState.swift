import SwiftData
import SwiftUI
import ASTRAModels

/// One task in the list under the task title. A value, so the list keeps
/// working when a task is deleted while it is open.
@MainActor
struct WorkspaceTaskPickerEntry: Equatable, Identifiable {
    let id: PersistentIdentifier
    let title: String
    let group: WorkspaceTaskPickerGroup
    let state: WorkspaceHeaderTaskState
    let lastActivity: Date
    let hasNewResult: Bool
    let isPinned: Bool

    /// The tasks of one workspace, in the groups of the board, where something
    /// happened last first. It sorts, so call it when the list opens and not in
    /// a `body`.
    static func entries(
        from tasks: [AgentTask],
        activities: [PersistentIdentifier: TaskActivityPresentation] = [:],
        waits: TaskPageWaits = TaskPageWaits()
    ) -> [WorkspaceTaskPickerEntry] {
        var lanes: [KanbanCategory: [AgentTask]] = [:]
        var atPage: [PersistentIdentifier: TaskPageWait] = [:]
        for task in WorkspaceTasksPageContent.boardTasks(tasks) {
            let wait = waits.wait(of: task, activity: activities[task.persistentModelID])
            if let wait { atPage[task.persistentModelID] = wait }
            // As on the board: what waits for the person is in Review.
            guard let lane = wait != nil ? .review : KanbanCategory.allCases.first(where: { $0.includes(task) })
            else { continue }
            lanes[lane, default: []].append(task)
        }
        var entries: [WorkspaceTaskPickerEntry] = []
        for lane in KanbanCategory.allCases {
            for candidate in Candidate.sorted(lanes[lane] ?? [], in: lane) {
                let task = candidate.task
                let wait = atPage[task.persistentModelID]
                guard let group = wait != nil ? .needsInput : WorkspaceTaskPickerGroup(lane: lane, status: task.status)
                else { continue }
                entries.append(WorkspaceTaskPickerEntry(
                    id: task.persistentModelID,
                    title: task.title,
                    group: group,
                    state: .resolve(
                        status: task.status, isDone: task.isDone,
                        activity: activities[task.persistentModelID], wait: wait
                    ),
                    lastActivity: candidate.lastActivity,
                    hasNewResult: wait == nil && NewResultDot.isShown(for: task),
                    isPinned: task.isPinned
                ))
            }
        }
        return entries
    }

    /// What the order needs, read once: reading models inside the comparison
    /// costs more than the sort.
    private struct Candidate {
        let task: AgentTask
        let lastActivity: Date
        let queuePosition: Int

        /// The queue keeps the order in which it runs. What waits for the
        /// person has a group of its own, so it needs no rule here.
        @MainActor
        static func sorted(_ tasks: [AgentTask], in lane: KanbanCategory) -> [Candidate] {
            let candidates = tasks.map { task in
                Candidate(
                    task: task,
                    lastActivity: TaskLastActivity.date(of: task),
                    queuePosition: lane == .queued ? task.queuePosition : 0
                )
            }
            return candidates.sorted { first, second in
                if first.queuePosition != second.queuePosition { return first.queuePosition < second.queuePosition }
                return first.lastActivity > second.lastActivity
            }
        }
    }
}

/// The groups of the list, in the order it shows them. They are the lanes of
/// the board, with Review split into what waits for the person and what does not.
enum WorkspaceTaskPickerGroup: CaseIterable, Hashable, Sendable {
    case needsInput
    case running
    case queued
    case finished
    case closed

    init?(lane: KanbanCategory, status: TaskStatus) {
        switch lane {
        case .drafts: return nil
        case .queued: self = .queued
        case .running: self = .running
        case .review: self = status == .pendingUser ? .needsInput : .finished
        case .done: self = .closed
        }
    }

    var title: String {
        switch self {
        case .needsInput: "Needs input"
        case .running: "Running"
        case .queued: "Queued"
        case .finished: "Finished"
        case .closed: "Closed"
        }
    }

    /// The board holds the rest.
    var limit: Int {
        switch self {
        case .needsInput, .running, .queued: 8
        case .finished, .closed: 5
        }
    }

    /// Closed work is filed away. It comes back only for who looks for it.
    var showsOnlyInSearch: Bool { self == .closed }
}

/// What the list shows and which row Return opens. The groups are computed
/// when it opens and when the text changes, never while drawing.
@MainActor
struct WorkspaceTaskPickerState: Equatable {
    struct Section: Equatable, Identifiable {
        let group: WorkspaceTaskPickerGroup
        let entries: [WorkspaceTaskPickerEntry]
        var id: WorkspaceTaskPickerGroup { group }
    }

    enum Selection: Hashable {
        case task(PersistentIdentifier)
        /// The last row, "Show the board".
        case board
    }

    private let entries: [WorkspaceTaskPickerEntry]
    private let openTaskID: PersistentIdentifier?
    private(set) var query = ""
    private(set) var sections: [Section]
    private(set) var selection: Selection?

    /// - Parameter entries: in the order `WorkspaceTaskPickerEntry.entries` gives.
    init(entries: [WorkspaceTaskPickerEntry], openTaskID: PersistentIdentifier?) {
        self.entries = entries
        self.openTaskID = openTaskID
        sections = Self.sections(of: entries, query: "")
        selection = initialSelection
    }

    /// The text without the spaces around it.
    var searchText: String { Self.trimmed(query) }

    /// A text field writes its text again on Return, before it submits. The
    /// selection starts over only when the person searches for something else.
    mutating func setQuery(_ text: String) {
        guard text != query else { return }
        let isSameSearch = Self.trimmed(text) == searchText
        query = text
        guard !isSameSearch else { return }
        sections = Self.sections(of: entries, query: searchText)
        selection = searchText.isEmpty ? initialSelection : firstTask
    }

    mutating func moveSelection(by offset: Int) {
        let rows = selectableRows
        guard let current = selection.flatMap({ rows.firstIndex(of: $0) }) else {
            selection = offset > 0 ? rows.first : rows.last
            return
        }
        selection = rows[min(max(current + offset, 0), rows.count - 1)]
    }

    private var selectableRows: [Selection] {
        sections.flatMap(\.entries).map { .task($0.id) } + [.board]
    }

    private var firstTask: Selection? {
        sections.first?.entries.first.map { .task($0.id) }
    }

    /// The open task, so the person sees where they are. It is not in the list
    /// when it is closed or older than the ones a group shows.
    private var initialSelection: Selection? {
        guard let openTaskID, sections.contains(where: { $0.entries.contains { $0.id == openTaskID } }) else {
            return firstTask
        }
        return .task(openTaskID)
    }

    private static func sections(of entries: [WorkspaceTaskPickerEntry], query: String) -> [Section] {
        let matches = query.isEmpty ? entries : entries.filter { $0.title.localizedStandardContains(query) }
        let groups = Dictionary(grouping: matches, by: \.group)
        return WorkspaceTaskPickerGroup.allCases.compactMap { group in
            guard let found = groups[group], !query.isEmpty || !group.showsOnlyInSearch else { return nil }
            return Section(group: group, entries: Array(found.prefix(group.limit)))
        }
    }

    private static func trimmed(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
