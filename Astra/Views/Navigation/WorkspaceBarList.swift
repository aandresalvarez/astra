import Foundation
import ASTRAModels

/// The rows of the workspace bar, from top to bottom: the workspaces, and the
/// disclosure that holds the ones without a star.
///
/// The groups are the ones of `WorkspaceSidebarOrdering`. Starred workspaces
/// stay on screen and the others close behind "Other workspaces". They stay in
/// the open when nothing is starred, because then no workspace is less used
/// than another, and when there is only one of them.
///
/// Archived workspaces are in neither group. They close behind "Archived" at the
/// end of the list, and a list without any does not mention them.
struct WorkspaceBarList {
    /// Something the arrow keys can stop at.
    enum Stop: Hashable {
        case workspace(UUID)
        case others
        case archived
    }

    struct Others: Equatable {
        /// Every workspace in the group, also the selected one.
        let count: Int
        /// The ones not on screen now.
        let hiddenCount: Int
        /// What happens in the ones not on screen, so that a closed group never
        /// hides a task that runs or needs the person.
        let hiddenActivity: WorkspaceBarActivity
        let isOpen: Bool
    }

    /// It says nothing about tasks: nothing runs or waits there.
    struct Archived: Equatable {
        let count: Int
        let isOpen: Bool
    }

    enum Entry: Identifiable {
        case workspace(Workspace)
        case others(Others)
        case archived(Archived)

        var id: Stop {
            switch self {
            case .workspace(let workspace): .workspace(workspace.id)
            case .others: .others
            case .archived: .archived
            }
        }
    }

    let entries: [Entry]
    /// The workspaces that are not archived. Only these have an order to choose.
    let inUseCount: Int

    /// - Parameters:
    ///   - ordered: workspaces in the order of `WorkspaceSidebarOrdering.ordered`.
    ///   - isNarrow: the narrow bar has no place for archived workspaces. It
    ///     shows one while it is the selected one, so that the tile of what is
    ///     on screen is always there.
    init(
        ordered: [Workspace],
        selectedID: UUID?,
        isOthersOpen: Bool,
        isArchivedOpen: Bool = false,
        isNarrow: Bool = false,
        activity: [UUID: WorkspaceBarActivity] = [:]
    ) {
        let inUse = ordered.filter { !$0.isArchived }
        let archived = ordered.filter(\.isArchived)
        inUseCount = inUse.count
        entries = Self.entries(inUse: inUse, selectedID: selectedID, isOthersOpen: isOthersOpen, activity: activity)
            + Self.entries(archived: archived, selectedID: selectedID, isOpen: isArchivedOpen, isNarrow: isNarrow)
    }

    /// Where the window goes when the open workspace leaves the list. Nil: there
    /// is no other one in use.
    static func firstInUse(ordered: [Workspace]) -> Workspace? { ordered.first { !$0.isArchived } }

    private static func entries(
        archived: [Workspace], selectedID: UUID?, isOpen: Bool, isNarrow: Bool
    ) -> [Entry] {
        let shown = isOpen && !isNarrow ? archived : archived.filter { $0.id == selectedID }
        guard !archived.isEmpty, !isNarrow else { return shown.map(Entry.workspace) }
        return [.archived(Archived(count: archived.count, isOpen: isOpen))] + shown.map(Entry.workspace)
    }

    private static func entries(
        inUse ordered: [Workspace], selectedID: UUID?, isOthersOpen: Bool, activity: [UUID: WorkspaceBarActivity]
    ) -> [Entry] {
        let groups = WorkspaceSidebarOrdering.groups(ordered)
        guard groups.count > 1, let others = groups.last?.workspaces, others.count > 1 else {
            return ordered.map(Entry.workspace)
        }
        // The selected workspace keeps its place under the disclosure, so
        // opening the group moves nothing above it.
        let shown = isOthersOpen ? others : others.filter { $0.id == selectedID }
        let shownIDs = Set(shown.map(\.id))
        let hidden = others.filter { !shownIDs.contains($0.id) }
        return groups[0].workspaces.map(Entry.workspace)
            + [.others(Others(
                count: others.count,
                hiddenCount: hidden.count,
                hiddenActivity: hidden.reduce(WorkspaceBarActivity()) { $0 + (activity[$1.id] ?? WorkspaceBarActivity()) },
                isOpen: isOthersOpen
            ))]
            + shown.map(Entry.workspace)
    }

    var stops: [Stop] { entries.map(\.id) }

    /// Where an arrow key goes. It stops at both ends, and starts at the first
    /// row when the stop it came from is no longer there.
    func stop(from current: Stop?, by step: Int) -> Stop? {
        let stops = stops
        guard let current, let index = stops.firstIndex(of: current) else { return stops.first }
        return stops[min(max(index + step, 0), stops.count - 1)]
    }
}

/// The words of a workspace row, for its tooltip and for VoiceOver.
enum WorkspaceBarText {
    static func tooltip(name: String, path: String, activity: WorkspaceBarActivity) -> String {
        [name, path, activity.summary].filter { !$0.isEmpty }.joined(separator: "\n")
    }

    static func others(_ count: Int) -> String { "Other workspaces (\(count))" }

    static func archived(_ count: Int) -> String { "Archived (\(count))" }

    static func othersValue(_ others: WorkspaceBarList.Others) -> String {
        ([others.isOpen ? "Open" : "Closed"] + others.hiddenActivity.phrases).joined(separator: ", ")
    }
}
