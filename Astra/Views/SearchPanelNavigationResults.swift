import Foundation
import ASTRAModels

/// What the search panel lists with workspace navigation. It runs on the main
/// actor for each key press, over every task of the person: it reads each date
/// once, and the long texts only while there is still room in the list.
extension SearchPanelOverlayResults {
    static let pinnedLimit = 8
    static let recentLimit = 9
    static let workspaceLimit = 5
    static let taskLimit = 12

    @MainActor
    static func navigationList(searchText: String, tasks: [AgentTask], workspaces: [Workspace]) -> SearchPanelList {
        let query = SearchPanelList.query(of: searchText)
        return PerformanceTelemetry.measure(
            query.isEmpty ? "search_panel_recent_tasks" : "search_panel_filter_tasks",
            thresholdMilliseconds: PerformanceTelemetry.uiFrameThresholdMilliseconds,
            fields: fields(query: query.isEmpty ? nil : query, taskCount: tasks.count, workspaceCount: workspaces.count),
            resultFields: { ["result_count": PerformanceTelemetryFields.count($0.rows.count)] }
        ) {
            // The answer of a merged run is found in the task that grows.
            let tasks = RoutineMergedRuns.leftOut(of: tasks.filter(\.isLive))
            let sections = query.isEmpty
                ? latest(of: tasks, archive: SearchPanelArchive(workspaces))
                : matches(for: query, tasks: tasks, workspaces: workspaces)
            return SearchPanelList(searchText: searchText, sections: sections)
        }
    }

    // MARK: Before typing

    @MainActor
    private static func latest(of tasks: [AgentTask], archive: SearchPanelArchive) -> [SearchPanelList.Section] {
        var pinned = NewestTasks(limit: pinnedLimit)
        var recent = NewestTasks(limit: recentLimit)
        for task in tasks where !archive.holds(task) {
            var entry: NewestTasks.Entry? = .init(task: task, date: TaskLastActivity.date(of: task))
            // One that finds no place among the pinned ones is still recent.
            if task.isPinned, !task.isDone { entry = entry.flatMap { pinned.insert($0) } }
            if let entry { recent.insert(entry) }
        }
        return [
            .init(group: .pinned, rows: pinned.entries.map { SearchPanelRow($0.task) }),
            .init(group: .recent, rows: recent.entries.map { SearchPanelRow($0.task) })
        ]
    }

    // MARK: After typing

    @MainActor
    private static func matches(
        for query: String, tasks: [AgentTask], workspaces: [Workspace]
    ) -> [SearchPanelList.Section] {
        [
            .init(group: .workspaces, rows: matchingWorkspaces(query, in: workspaces).map(SearchPanelRow.init)),
            .init(group: .tasks, rows: matchingTasks(
                query, in: tasks, archive: SearchPanelArchive(workspaces)
            ).map(SearchPanelRow.init))
        ]
    }

    /// The archived ones come after all that are in use.
    @MainActor
    private static func matchingWorkspaces(_ query: String, in workspaces: [Workspace]) -> [Workspace] {
        let live = workspaces.filter(\.isLive)
        let found = matchesByName(query, in: live.filter { !$0.isArchived })
            + matchesByName(query, in: live.filter(\.isArchived))
        return Array(found.prefix(workspaceLimit))
    }

    /// By name first: the list does not show the path, so a match in it is hard
    /// to understand and must not be what Return opens.
    @MainActor
    private static func matchesByName(_ query: String, in workspaces: [Workspace]) -> [Workspace] {
        var byName: [Workspace] = [], byPath: [Workspace] = []
        for workspace in workspaces {
            if workspace.name.localizedCaseInsensitiveContains(query) {
                byName.append(workspace)
            } else if workspace.primaryPath.localizedCaseInsensitiveContains(query) {
                byPath.append(workspace)
            }
        }
        func sorted(_ found: [Workspace]) -> [Workspace] {
            found.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        }
        return sorted(byName) + sorted(byPath)
    }

    /// Those of archived workspaces only take the room that is left.
    @MainActor
    private static func matchingTasks(
        _ query: String, in tasks: [AgentTask], archive: SearchPanelArchive
    ) -> [AgentTask] {
        var inUse: [AgentTask] = [], archived: [AgentTask] = []
        for task in tasks {
            if archive.holds(task) { archived.append(task) } else { inUse.append(task) }
        }
        let found = matchingTasks(query, in: inUse, limit: taskLimit)
        guard found.count < taskLimit, !archived.isEmpty else { return found }
        return found + matchingTasks(query, in: archived, limit: taskLimit - found.count)
    }

    /// Those with the text in their title, then those with it in their goal or
    /// their workspace, each from new to old.
    @MainActor
    private static func matchingTasks(_ query: String, in tasks: [AgentTask], limit: Int) -> [AgentTask] {
        var titled = NewestTasks(limit: limit)
        var others: [AgentTask] = []
        for task in tasks {
            if task.title.localizedCaseInsensitiveContains(query) {
                titled.insert(.init(task: task, date: TaskLastActivity.date(of: task)))
            } else {
                others.append(task)
            }
        }
        var found = titled.entries.map(\.task)
        guard found.count < limit else { return found }

        // A goal can be a whole document. From new to old, the search ends
        // when the list is full.
        var workspaceMatches: [ObjectIdentifier: Bool] = [:]
        func isInMatchingWorkspace(_ task: AgentTask) -> Bool {
            guard let workspace = task.workspace else { return false }
            let key = ObjectIdentifier(workspace)
            if let known = workspaceMatches[key] { return known }
            let matches = workspace.name.localizedCaseInsensitiveContains(query)
                || workspace.primaryPath.localizedCaseInsensitiveContains(query)
            workspaceMatches[key] = matches
            return matches
        }
        let byDate = others
            .map { NewestTasks.Entry(task: $0, date: TaskLastActivity.date(of: $0)) }
            .sorted { $0.isNewer(than: $1) }
        for entry in byDate
        where isInMatchingWorkspace(entry.task) || entry.task.goal.localizedCaseInsensitiveContains(query) {
            found.append(entry.task)
            if found.count == limit { break }
        }
        return found
    }
}

/// The newest of many tasks, without sorting all of them.
private struct NewestTasks {
    struct Entry {
        let task: AgentTask
        let date: Date

        func isNewer(than other: Entry) -> Bool {
            if date != other.date { return date > other.date }
            // Equal dates must not let the order change between two key presses.
            return task.id.uuidString < other.task.id.uuidString
        }
    }

    let limit: Int
    private(set) var entries: [Entry] = []

    init(limit: Int) {
        self.limit = limit
    }

    /// Returns the task that has no place: this one, or the one it pushes out.
    @discardableResult
    mutating func insert(_ entry: Entry) -> Entry? {
        let place = entries.firstIndex { entry.isNewer(than: $0) } ?? entries.endIndex
        guard place < limit else { return entry }
        entries.insert(entry, at: place)
        return entries.count > limit ? entries.removeLast() : nil
    }
}
