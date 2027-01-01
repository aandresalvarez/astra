import Foundation
import ASTRAModels

/// How this install orders the workspace bar, and whether "Other workspaces" and
/// "Archived" are open. The order is the one of the sidebar the bar replaces,
/// under the same keys, so both show the same list.
///
/// An archived workspace keeps its place in the order for when it returns, so
/// callers pass every workspace.
@MainActor
final class WorkspaceBarPreferences: ObservableObject {
    @Published private(set) var sortMode: WorkspaceSidebarSortMode
    @Published private(set) var ordering: WorkspaceSidebarOrderingState
    @Published private(set) var isOthersOpen: Bool
    @Published private(set) var isArchivedOpen: Bool

    static let othersOpenKey = "astra.workspaceBar.othersOpen.v1"
    static let archivedOpenKey = "astra.workspaceBar.archivedOpen.v1"

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        sortMode = Self.storedSortMode(in: defaults)
        ordering = WorkspaceSidebarOrderingStore.load(defaults: defaults)
        isOthersOpen = defaults.bool(forKey: Self.othersOpenKey)
        isArchivedOpen = defaults.bool(forKey: Self.archivedOpenKey)
    }

    func ordered(_ workspaces: [Workspace]) -> [Workspace] {
        WorkspaceSidebarOrdering.ordered(workspaces, mode: sortMode, state: ordering)
    }

    /// Reads the stored values again: another window can have changed them
    /// since this one last showed the bar.
    func reload() {
        let storedMode = Self.storedSortMode(in: defaults)
        if storedMode != sortMode { sortMode = storedMode }
        let storedOrdering = WorkspaceSidebarOrderingStore.load(defaults: defaults)
        if storedOrdering != ordering { ordering = storedOrdering }
        let storedOpen = defaults.bool(forKey: Self.othersOpenKey)
        if storedOpen != isOthersOpen { isOthersOpen = storedOpen }
        let storedArchivedOpen = defaults.bool(forKey: Self.archivedOpenKey)
        if storedArchivedOpen != isArchivedOpen { isArchivedOpen = storedArchivedOpen }
    }

    func setOthersOpen(_ isOpen: Bool) {
        guard isOpen != isOthersOpen else { return }
        isOthersOpen = isOpen
        defaults.set(isOpen, forKey: Self.othersOpenKey)
    }

    func setArchivedOpen(_ isOpen: Bool) {
        guard isOpen != isArchivedOpen else { return }
        isArchivedOpen = isOpen
        defaults.set(isOpen, forKey: Self.archivedOpenKey)
    }

    func setSortMode(_ mode: WorkspaceSidebarSortMode, workspaces: [Workspace]) {
        guard mode != sortMode else { return }
        if mode == .manual {
            var state = ordering
            state.manualOrderIDs = WorkspaceSidebarOrdering.manualOrderIDsForEnteringManual(
                workspaces, currentMode: sortMode, state: state)
            save(state)
        }
        sortMode = mode
        defaults.set(mode.rawValue, forKey: AppStorageKeys.workspaceSidebarSortMode)
    }

    func recordUse(of workspaceID: UUID?, workspaces: [Workspace], at date: Date = Date()) {
        guard let workspaceID else { return }
        // A window that has not read its workspaces yet knows none of them.
        // Pruning to that list would forget the order for good.
        var state = workspaces.isEmpty ? ordering : ordering.pruned(to: workspaces)
        state.recordUse(of: workspaceID, at: date)
        save(state)
    }

    /// Moves a workspace next to another of its group. It does nothing outside
    /// the manual order, where the position is not the person's to choose.
    @discardableResult
    func move(_ sourceID: UUID, onto targetID: UUID, workspaces: [Workspace]) -> Bool {
        guard sortMode == .manual,
              let order = WorkspaceSidebarOrdering.reorderedManualIDs(
                moving: sourceID, onto: targetID, workspaces: workspaces, storedIDs: ordering.manualOrderIDs)
        else { return false }
        var state = ordering
        state.manualOrderIDs = order
        save(state)
        return true
    }

    private func save(_ state: WorkspaceSidebarOrderingState) {
        guard state != ordering else { return }
        ordering = state
        WorkspaceSidebarOrderingStore.save(state, defaults: defaults)
    }

    private static func storedSortMode(in defaults: UserDefaults) -> WorkspaceSidebarSortMode {
        defaults.string(forKey: AppStorageKeys.workspaceSidebarSortMode)
            .flatMap(WorkspaceSidebarSortMode.init(rawValue:)) ?? .name
    }
}
