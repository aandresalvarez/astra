import Foundation
import SwiftData
import ASTRAModels

/// The groups of the All tasks page, in the order it shows them. A task is in
/// the first one that fits.
enum AllTasksGroup: CaseIterable, Hashable, Sendable {
    case needsYou
    case running
    case queued
    case newResults
    case pinned
    case thisWeek
    case older
    /// Filed away. Only a search shows it: "no tasks" about a task that exists
    /// would be wrong.
    case closed

    var title: String {
        switch self {
        case .needsYou: "Needs you"
        case .running: "Running"
        case .queued: "Queued"
        case .newResults: "New results"
        case .pinned: "Pinned"
        case .thisWeek: "This week"
        case .older: "Older"
        case .closed: "Closed"
        }
    }
}

/// One task on the page. A value, so that drawing it again reads nothing from
/// the store, and a task that was just deleted can still be drawn once.
struct AllTasksRow: Equatable, Identifiable {
    struct Workspace: Equatable, Sendable {
        let id: UUID
        let name: String
        let tile: WorkspaceTileLook
    }

    let id: PersistentIdentifier
    let title: String
    let group: AllTasksGroup
    let status: TaskStatus
    let isDone: Bool
    /// Set while a message of the task runs or waits, and while the task waits
    /// for the person at its page. The status says the rest.
    let liveState: WorkspaceHeaderTaskState?
    /// Nil for a task that belongs to no workspace.
    let workspace: Workspace?
    let date: Date
    let isPinned: Bool
    /// What a saved message of the task asks the person, or what a capability or
    /// the page of the task needs from them.
    var decision: String?
    /// Set for a task that stopped because of a capability.
    var stop: CapabilityStop?
}

struct AllTasksSection: Equatable, Identifiable {
    let group: AllTasksGroup
    let rows: [AllTasksRow]
    var id: AllTasksGroup { group }
}

/// Everything the page can show, grouped and ordered. The tasks of an archived
/// workspace are not on it. `WorkspaceBarActivityModel` makes it, outside the
/// view update.
struct AllTasksContent: Equatable {
    /// In the order of the page, without the empty ones.
    let sections: [AllTasksSection]
    /// The start of the day the groups and the dates belong to.
    let day: Date

    @MainActor
    init(
        tasks: [AgentTask],
        activities: [PersistentIdentifier: TaskActivityPresentation],
        stops: [PersistentIdentifier: CapabilityStop] = [:],
        waits: TaskPageWaits = TaskPageWaits(),
        now: Date = Date(),
        calendar: Calendar = .current
    ) {
        day = calendar.startOfDay(for: now)
        let oldest = Self.firstRecentDay(now: now, calendar: calendar)
        // There are far fewer workspaces than tasks, and each read of a stored
        // property costs.
        var workspaces: [ObjectIdentifier: (row: AllTasksRow.Workspace?, isArchived: Bool)] = [:]
        var groups: [AllTasksGroup: [(row: AllTasksRow, order: Date)]] = [:]

        let merged = RoutineMergedRuns(in: tasks)
        for task in tasks where !merged.contains(task) {
            // Read once each: every read goes through the store's machinery,
            // and this runs up to four times a second while a task streams.
            let id = task.persistentModelID
            let activity = activities[id]
            let isDone = task.isDone
            let isPinned = task.isPinned
            let date = TaskLastActivity.date(of: task)
            let stop = stops[id]
            let wait = waits.wait(of: task, activity: activity)
            guard let group = Self.group(
                of: task, activity: activity, isBlocked: stop != nil, waitsAtPage: wait != nil,
                isDone: isDone, isPinned: isPinned, isOld: date < oldest
            ) else { continue }
            let workspace = task.workspace.map { workspace in
                let key = ObjectIdentifier(workspace)
                if let known = workspaces[key] { return known }
                let value = Self.known(workspace)
                workspaces[key] = value
                return value
            }
            guard workspace?.isArchived != true else { continue }
            let status = task.status
            // A task that waits at its page can go on writing.
            let isRunning = group == .running || (wait != nil && activity?.isRunning == true)
            let decision = wait.map(TaskPageWords.waiting) ?? activity?.decisionText
            let shownStop = group == .needsYou && decision == nil ? stop : nil
            groups[group, default: []].append((
                row: AllTasksRow(
                    id: id,
                    title: task.title,
                    group: group,
                    status: status,
                    isDone: isDone,
                    liveState: wait.map { .waiting($0) }
                        ?? activity.map { .resolve(status: status, isDone: isDone, activity: $0) },
                    workspace: workspace?.row,
                    // A streamed answer moves the date many times a second. The
                    // page shows minutes, so it must not change more often.
                    date: isRunning ? Self.minute(of: date) : date,
                    isPinned: isPinned,
                    decision: decision ?? shownStop?.sentence,
                    stop: shownStop
                ),
                // For the same reason running tasks go by the start of their
                // work: by the date they would change places all the time.
                order: isRunning ? activity?.request?.submittedAt ?? task.createdAt : date
            ))
        }

        sections = AllTasksGroup.allCases.compactMap { group in
            guard let rows = groups[group] else { return nil }
            // Equal dates keep the order of the store, so that rows stay in place.
            let sorted = rows.enumerated().sorted {
                ($0.element.order, $1.offset) > ($1.element.order, $0.offset)
            }
            return AllTasksSection(group: group, rows: sorted.map(\.element.row))
        }
    }

    private static func known(_ workspace: Workspace) -> (row: AllTasksRow.Workspace?, isArchived: Bool) {
        guard workspace.isLive else { return (nil, false) }
        let row = AllTasksRow.Workspace(id: workspace.id, name: workspace.name, tile: WorkspaceTileLook(workspace))
        return (row, workspace.isArchived)
    }

    /// Nil for a task that has no place here: a draft becomes a task when it is sent.
    private static func group(
        of task: AgentTask, activity: TaskActivityPresentation?, isBlocked: Bool, waitsAtPage: Bool,
        isDone: Bool, isPinned: Bool, isOld: Bool
    ) -> AllTasksGroup? {
        // Before the rules about drafts and closed tasks: the bar counts a
        // closed task while a message sent to it runs, and so must the page.
        switch WorkspaceBarTaskState(
            task: task, activity: activity, isBlocked: isBlocked, waitsAtPage: waitsAtPage
        ) {
        case .needsYou: return .needsYou
        case .running: return .running
        case .waiting: return .queued
        case .newResult: return .newResults
        case nil: break
        }
        if TaskHygiene.isHiddenFromBoard(task) { return nil }
        if isDone { return .closed }
        if isPinned { return .pinned }
        return isOld ? .older : .thisWeek
    }

    /// `TaskLastActivity.isOlderThanAWeek` as one date. That rule asks the
    /// calendar three times, which adds up over every task of the store.
    static func firstRecentDay(now: Date, calendar: Calendar) -> Date {
        let today = calendar.startOfDay(for: now)
        return calendar.date(byAdding: .day, value: -TaskLastActivity.recentDays, to: today) ?? today
    }

    private static func minute(of date: Date) -> Date {
        Date(timeIntervalSinceReferenceDate: (date.timeIntervalSinceReferenceDate / 60).rounded(.down) * 60)
    }
}

// MARK: - Finding

extension AllTasksContent {
    /// The sections whose tasks match, by their name or by their workspace. An
    /// empty search shows all of them but the closed tasks.
    func sections(matching text: String) -> [AllTasksSection] {
        let text = Self.trimmed(text)
        guard !text.isEmpty else { return sections.filter { $0.group != .closed } }
        var workspaces: [UUID: Bool] = [:]
        func matches(_ workspace: AllTasksRow.Workspace) -> Bool {
            if let known = workspaces[workspace.id] { return known }
            let result = workspace.name.localizedStandardContains(text)
            workspaces[workspace.id] = result
            return result
        }
        return sections.compactMap { section in
            let rows = section.rows.filter {
                $0.title.localizedStandardContains(text) || $0.workspace.map(matches) == true
            }
            return rows.isEmpty ? nil : AllTasksSection(group: section.group, rows: rows)
        }
    }

    static func trimmed(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The tasks of the first group, for who looks up why each one waits.
    var needsYouTaskIDs: [PersistentIdentifier] {
        sections.first { $0.group == .needsYou }?.rows.map(\.id) ?? []
    }
}

// MARK: - One lazy list

/// A line of the page: the title of a group, or a task. The page is one flat
/// list of these, because "Older" can have hundreds of tasks and only a flat
/// list builds the rows it shows and no others.
enum AllTasksItem: Equatable, Identifiable {
    /// `isOpen` is nil for a group that cannot be closed.
    case group(AllTasksGroup, count: Int, isOpen: Bool?)
    /// A row draws its own part of the card, so it knows if it is at an end.
    case task(AllTasksRow, isFirst: Bool, isLast: Bool)

    enum ID: Hashable {
        case group(AllTasksGroup)
        case task(PersistentIdentifier)
    }

    var id: ID {
        switch self {
        case .group(let group, _, _): .group(group)
        case .task(let row, _, _): .task(row.id)
        }
    }

    var row: AllTasksRow? {
        if case .task(let row, _, _) = self { return row }
        return nil
    }

    static func items(of sections: [AllTasksSection], isOlderOpen: Bool, isFinding: Bool) -> [AllTasksItem] {
        sections.flatMap { section -> [AllTasksItem] in
            // Closed, it would hide what the person looks for.
            let isOpen: Bool? = section.group == .older && !isFinding ? isOlderOpen : nil
            let title = AllTasksItem.group(section.group, count: section.rows.count, isOpen: isOpen)
            guard isOpen != false else { return [title] }
            let last = section.rows.count - 1
            return [title] + section.rows.enumerated().map { index, row in
                .task(row, isFirst: index == 0, isLast: index == last)
            }
        }
    }
}

/// The lines for what the page shows now. The page draws more often than they
/// change (the pointer, a resize), and a search goes over every task. It is a
/// plain object, so filling it does not draw the page again.
@MainActor
final class AllTasksItemCache {
    private struct Key: Equatable {
        // Compared by its storage while it is the same value.
        let content: AllTasksContent
        let text: String
        let isOlderOpen: Bool
    }

    private var key: Key?
    private var items: [AllTasksItem] = []
    private(set) var buildCountForTesting = 0

    func items(of content: AllTasksContent, matching text: String, isOlderOpen: Bool) -> [AllTasksItem] {
        let text = AllTasksContent.trimmed(text)
        let wanted = Key(content: content, text: text, isOlderOpen: isOlderOpen)
        guard wanted != key else { return items }
        key = wanted
        buildCountForTesting += 1
        items = AllTasksItem.items(
            of: content.sections(matching: text), isOlderOpen: isOlderOpen, isFinding: !text.isEmpty)
        return items
    }
}
