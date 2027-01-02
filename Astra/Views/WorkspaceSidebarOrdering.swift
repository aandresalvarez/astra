import Foundation
import UniformTypeIdentifiers
import ASTRAModels

/// User-selectable ordering inside each workspace group. Starred workspaces
/// remain a distinct first group in every mode, and archived ones the last;
/// changing sort never mutates durable workspace state.
enum WorkspaceSidebarSortMode: String, CaseIterable, Identifiable {
    case name
    case recent
    case manual

    var id: String { rawValue }

    var title: String {
        switch self {
        case .name: "Name"
        case .recent: "Recently used"
        case .manual: "Manual"
        }
    }

    var systemImage: String {
        switch self {
        case .name: "textformat"
        case .recent: "clock"
        case .manual: "line.3.horizontal"
        }
    }
}

/// Local presentation state. This deliberately does not live on `Workspace`:
/// recency and manual position are per-install UI preferences, unlike
/// stars, which are durable and exported with the workspace.
struct WorkspaceSidebarOrderingState: Equatable {
    var manualOrderIDs: [UUID] = []
    var recentUseDates: [UUID: Date] = [:]

    mutating func recordUse(of workspaceID: UUID, at date: Date = Date()) {
        recentUseDates[workspaceID] = date
    }

    func pruned(to workspaces: [Workspace]) -> WorkspaceSidebarOrderingState {
        let validIDs = Set(workspaces.map(\.id))
        return WorkspaceSidebarOrderingState(
            manualOrderIDs: manualOrderIDs.filter(validIDs.contains),
            recentUseDates: recentUseDates.filter { validIDs.contains($0.key) }
        )
    }
}

enum WorkspaceSidebarOrdering {
    static func ordered(
        _ workspaces: [Workspace],
        mode: WorkspaceSidebarSortMode,
        state: WorkspaceSidebarOrderingState
    ) -> [Workspace] {
        let manualOrder = normalizedManualOrderIDs(state.manualOrderIDs, workspaces: workspaces)
        let manualRanks = Dictionary(uniqueKeysWithValues: manualOrder.enumerated().map { ($0.element, $0.offset) })

        return workspaces.sorted { lhs, rhs in
            if lhs.isArchived != rhs.isArchived { return rhs.isArchived }
            if lhs.isStarred != rhs.isStarred {
                return lhs.isStarred && !rhs.isStarred
            }

            switch mode {
            case .name:
                return nameOrdered(lhs, before: rhs)
            case .recent:
                let lhsDate = state.recentUseDates[lhs.id]
                let rhsDate = state.recentUseDates[rhs.id]
                if lhsDate != rhsDate {
                    if let lhsDate, let rhsDate { return lhsDate > rhsDate }
                    return lhsDate != nil
                }
                return nameOrdered(lhs, before: rhs)
            case .manual:
                let lhsRank = manualRanks[lhs.id] ?? Int.max
                let rhsRank = manualRanks[rhs.id] ?? Int.max
                if lhsRank != rhsRank { return lhsRank < rhsRank }
                return nameOrdered(lhs, before: rhs)
            }
        }
    }

    /// The starred ones, then the others, without an empty group.
    static func groups(_ workspaces: [Workspace]) -> [[Workspace]] {
        [workspaces.filter(\.isStarred), workspaces.filter { !$0.isStarred }].filter { !$0.isEmpty }
    }

    static func normalizedManualOrderIDs(_ storedIDs: [UUID], workspaces: [Workspace]) -> [UUID] {
        let validIDs = Set(workspaces.map(\.id))
        var seen: Set<UUID> = []
        var normalized = storedIDs.filter { validIDs.contains($0) && seen.insert($0).inserted }
        let missing = workspaces
            .filter { !seen.contains($0.id) }
            .sorted { nameOrdered($0, before: $1) }
            .map(\.id)
        normalized.append(contentsOf: missing)
        return normalized
    }

    /// Resolves the persisted ranks to use when the user enters Manual mode.
    /// A valid saved rank represents user intent and must survive temporary
    /// visits to Name or Recently used. The visible order is used only to seed
    /// Manual mode when none of the saved ranks belongs to a current workspace.
    static func manualOrderIDsForEnteringManual(
        _ workspaces: [Workspace],
        currentMode: WorkspaceSidebarSortMode,
        state: WorkspaceSidebarOrderingState
    ) -> [UUID] {
        let validIDs = Set(workspaces.map(\.id))
        let hasRestorableOrder = state.manualOrderIDs.contains(where: validIDs.contains)
        if hasRestorableOrder {
            return normalizedManualOrderIDs(state.manualOrderIDs, workspaces: workspaces)
        }

        return ordered(workspaces, mode: currentMode, state: state).map(\.id)
    }

    /// A drop on another group is rejected: reordering must never star, unstar,
    /// archive or restore a workspace as a hidden side effect.
    static func shareGroup(_ first: Workspace, _ second: Workspace) -> Bool {
        first.isStarred == second.isStarred && first.isArchived == second.isArchived
    }

    /// Moves a workspace relative to another workspace in the same group.
    static func reorderedManualIDs(
        moving sourceID: UUID,
        onto targetID: UUID,
        workspaces: [Workspace],
        storedIDs: [UUID]
    ) -> [UUID]? {
        guard sourceID != targetID,
              let source = workspaces.first(where: { $0.id == sourceID }),
              let target = workspaces.first(where: { $0.id == targetID }),
              shareGroup(source, target) else {
            return nil
        }

        var normalized = normalizedManualOrderIDs(storedIDs, workspaces: workspaces)
        let workspaceByID = Dictionary(uniqueKeysWithValues: workspaces.map { ($0.id, $0) })
        var groupIDs = normalized.filter { workspaceByID[$0]?.isStarred == source.isStarred }
        guard let sourceIndex = groupIDs.firstIndex(of: sourceID),
              let targetIndex = groupIDs.firstIndex(of: targetID) else {
            return nil
        }

        groupIDs.remove(at: sourceIndex)
        guard let adjustedTargetIndex = groupIDs.firstIndex(of: targetID) else { return nil }
        let insertionIndex = sourceIndex < targetIndex ? adjustedTargetIndex + 1 : adjustedTargetIndex
        groupIDs.insert(sourceID, at: min(insertionIndex, groupIDs.count))

        var nextGroupIndex = 0
        for index in normalized.indices where workspaceByID[normalized[index]]?.isStarred == source.isStarred {
            normalized[index] = groupIDs[nextGroupIndex]
            nextGroupIndex += 1
        }
        return normalized
    }

    private static func nameOrdered(_ lhs: Workspace, before rhs: Workspace) -> Bool {
        let comparison = lhs.name.localizedCaseInsensitiveCompare(rhs.name)
        if comparison != .orderedSame { return comparison == .orderedAscending }
        return lhs.id.uuidString < rhs.id.uuidString
    }
}

enum WorkspaceSidebarOrderingStore {
    private struct Payload: Codable {
        struct RecentUse: Codable {
            let workspaceID: UUID
            let date: Date
        }

        let manualOrderIDs: [UUID]
        let recentUses: [RecentUse]
    }

    static func load(defaults: UserDefaults = .standard) -> WorkspaceSidebarOrderingState {
        guard let data = defaults.data(forKey: AppStorageKeys.workspaceSidebarOrderingState),
              let payload = try? JSONDecoder().decode(Payload.self, from: data) else {
            return WorkspaceSidebarOrderingState()
        }
        return WorkspaceSidebarOrderingState(
            manualOrderIDs: payload.manualOrderIDs,
            recentUseDates: Dictionary(
                payload.recentUses.map { ($0.workspaceID, $0.date) },
                uniquingKeysWith: max
            )
        )
    }

    static func save(
        _ state: WorkspaceSidebarOrderingState,
        defaults: UserDefaults = .standard
    ) {
        let payload = Payload(
            manualOrderIDs: state.manualOrderIDs,
            recentUses: state.recentUseDates
                .map { Payload.RecentUse(workspaceID: $0.key, date: $0.value) }
                .sorted { $0.workspaceID.uuidString < $1.workspaceID.uuidString }
        )
        guard let data = try? JSONEncoder().encode(payload) else { return }
        defaults.set(data, forKey: AppStorageKeys.workspaceSidebarOrderingState)
    }
}

/// Ephemeral ownership for one workspace reorder gesture. SwiftUI's macOS
/// `onDrag` API does not report cancellation, so the view ends this state from
/// a mouse-button watchdog as well as from successful drop completion.
struct WorkspaceSidebarDragSessionState: Equatable {
    private(set) var sourceID: UUID?
    private(set) var dropTargetID: UUID?

    var isActive: Bool { sourceID != nil }

    mutating func begin(sourceID: UUID) {
        self.sourceID = sourceID
        dropTargetID = nil
    }

    mutating func setDropTarget(_ workspaceID: UUID?) {
        dropTargetID = workspaceID
    }

    mutating func end() {
        sourceID = nil
        dropTargetID = nil
    }
}

enum WorkspaceSidebarDragPayload {
    /// Use the same system-declared text-object bridge as ASTRA's working task
    /// and Kanban drags. A private type registered only as raw data started a
    /// drag session but AppKit never negotiated it with the SwiftUI destination.
    /// The prefix keeps the payload unambiguous from task IDs and other text.
    static let type = UTType.utf8PlainText
    private static let prefix = "astra-workspace-sidebar-drag:"

    static func provider(for workspaceID: UUID) -> NSItemProvider {
        NSItemProvider(object: "\(prefix)\(workspaceID.uuidString)" as NSString)
    }

    static func loadWorkspaceID(
        from providers: [NSItemProvider],
        completion: @escaping (UUID?) -> Void
    ) -> Bool {
        guard let provider = providers.first(where: { $0.hasItemConformingToTypeIdentifier(type.identifier) }) else {
            return false
        }
        provider.loadObject(ofClass: NSString.self) { object, _ in
            let rawValue = (object as? NSString).map(String.init)
            let workspaceID = rawValue.flatMap { value -> UUID? in
                guard value.hasPrefix(prefix) else { return nil }
                return UUID(uuidString: String(value.dropFirst(prefix.count)))
            }
            DispatchQueue.main.async { completion(workspaceID) }
        }
        return true
    }
}
