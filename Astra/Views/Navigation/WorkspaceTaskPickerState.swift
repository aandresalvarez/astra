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
    let updatedAt: Date
    let isUnread: Bool
    let isPinned: Bool

    /// The tasks of one workspace, grouped and ordered as the board does it.
    /// It sorts, so call it when the list opens and not in a `body`.
    static func entries(
        from tasks: [AgentTask],
        activities: [PersistentIdentifier: TaskActivityPresentation] = [:]
    ) -> [WorkspaceTaskPickerEntry] {
        var lanes: [KanbanCategory: [AgentTask]] = [:]
        for task in tasks where !TaskHygiene.isHiddenFromBoard(task) {
            guard let lane = KanbanCategory.allCases.first(where: { $0.includes(task) }) else { continue }
            lanes[lane, default: []].append(task)
        }
        return KanbanCategory.allCases.flatMap { lane in
            lane.sortedTasks(from: lanes[lane] ?? []).compactMap { task in
                WorkspaceTaskPickerGroup(lane: lane, status: task.status).map { group in
                    WorkspaceTaskPickerEntry(
                        id: task.persistentModelID,
                        title: task.title,
                        group: group,
                        state: .resolve(
                            status: task.status, isDone: task.isDone,
                            activity: activities[task.persistentModelID]
                        ),
                        updatedAt: task.updatedAt,
                        isUnread: task.shouldShowUnread,
                        isPinned: task.isPinned
                    )
                }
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
