import Foundation

/// What other workspaces have and this one does not: the other connections of a
/// capability, and capabilities that are not here yet.
struct WorkspaceCapabilityLibrary: Equatable {
    struct Connection: Equatable {
        let id: UUID
        let name: String
        let address: String
        /// Where it is on, by name.
        let workspaces: [String]
    }

    struct Entry: Equatable {
        let id: String
        let name: String
        let symbolName: String
        let detail: String
        let includes: String
        let takesConnections: Bool
        let connections: [Connection]
    }

    /// The ones a person uses somewhere. What is only installed, or could be
    /// added, is in "All capabilities".
    var entries: [Entry] = []
}

/// One capability of the page and its connections: first what the workspace
/// has, then what it could turn on.
struct WorkspaceCapabilityGroup: Identifiable, Equatable {
    struct Connection: Identifiable, Equatable {
        let id: UUID
        let name: String
        let address: String
        var isOn = false
        var isDefault = false
        var projects: WorkspaceCapabilityFacts.Projects?
        var cloudProject = ""
        var obstacle: CapabilityConnectionObstacle?
        /// Nil for one the workspace has. Else the workspaces where it is on.
        var elsewhere: [String]?

        var isHere: Bool { elsewhere == nil }
        var shownAddress: String { ConnectionAddress.shown(address) }
    }

    let item: WorkspaceCapabilityFacts.Item
    var connections: [Connection]

    var id: String { item.id }

    /// The connections that a task can choose from.
    var usable: [Connection] { connections.filter { $0.isOn && $0.obstacle == nil } }

    /// It is on, and none of its connections is. Its own switch is then the
    /// only one that can turn it off.
    var isOnWithoutConnection: Bool {
        item.isOn && item.takesConnections && !connections.contains(where: \.isOn)
    }

    /// Whether `row` is this capability or one of its connections.
    func holds(_ row: String?) -> Bool { row == id || connections.contains { $0.id.uuidString == row } }

    /// By name, whatever is on: the layout decides what comes first.
    static func all(in facts: WorkspaceCapabilityFacts, library: WorkspaceCapabilityLibrary) -> [Self] {
        let entries = Dictionary(library.entries.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var seen = Set<UUID>()
        for item in facts.items { seen.formUnion(item.connections.map(\.id)) }
        let here = facts.items.map { item in
            Self(
                item: item,
                connections: item.connections.map(Connection.init) + others(of: entries[item.id], besides: seen)
            )
        }
        let listed = Set(facts.items.map(\.id))
        let elsewhere = library.entries.filter { !listed.contains($0.id) }.map { entry in
            Self(
                item: WorkspaceCapabilityFacts.Item(
                    id: entry.id, name: entry.name, symbolName: entry.symbolName, detail: entry.detail,
                    source: .package(takesConnections: entry.takesConnections), isOn: false, includes: entry.includes
                ),
                connections: others(of: entry, besides: seen)
            )
        }
        return (here + elsewhere).sorted {
            WorkspaceCapabilityFacts.isBefore(($0.item.name, $0.id), ($1.item.name, $1.id))
        }
    }

    private static func others(
        of entry: WorkspaceCapabilityLibrary.Entry?, besides here: Set<UUID>
    ) -> [Connection] {
        (entry?.connections ?? [])
            .filter { !here.contains($0.id) }
            .map { Connection(id: $0.id, name: $0.name, address: $0.address, elsewhere: $0.workspaces) }
            .sorted {
                WorkspaceCapabilityFacts.isBefore(($0.name, $0.id.uuidString), ($1.name, $1.id.uuidString))
            }
    }
}

extension WorkspaceCapabilityGroup.Connection {
    init(_ connection: WorkspaceCapabilityFacts.Connection) {
        self.init(
            id: connection.id, name: connection.name, address: connection.address,
            isOn: connection.isOn, isDefault: connection.isDefault,
            projects: connection.projects, cloudProject: connection.cloudProject, obstacle: connection.obstacle
        )
    }
}

// MARK: - Order

/// Where every row is. What is on comes first when the page opens; from then on
/// a row keeps its place until the person leaves, also when it is turned off.
///
/// It is no observed state: `arrange` gives the same answer each time for the
/// same rows, so a view can ask it in a body.
@MainActor
final class WorkspaceCapabilityLayout {
    /// More rows of other workspaces than this wait behind one line.
    static let maximumOthers = 3
    /// More capabilities that are off than this wait behind one line.
    static let maximumOff = 6

    struct Section: Identifiable, Equatable {
        let group: WorkspaceCapabilityGroup
        /// The rows on screen, in their order.
        let connections: [WorkspaceCapabilityGroup.Connection]
        /// The connections of other workspaces behind one line.
        let folded: Int

        var id: String { group.id }

        /// One row for the capability and its one connection.
        var isMerged: Bool {
            group.item.takesConnections && connections.count == 1 && !group.isOnWithoutConnection
        }
    }

    struct Arrangement: Equatable {
        var sections: [Section] = []
        /// The capabilities that are off here, behind one line.
        var folded = 0
    }

    private var order: [String] = []
    private var foldedGroups = Set<String>()
    private var connectionOrder: [String: [UUID]] = [:]
    private var foldedConnections: [String: Set<UUID>] = [:]
    private var used: [String: WorkspaceCapabilityGroup] = [:]
    /// The order was made before the library was there, and nobody used a row.
    private var isProvisional = false

    /// - Parameters:
    ///   - isComplete: false while the library still loads. The order is then a
    ///     first one, and may still change.
    ///   - open: the groups whose other connections are unfolded.
    ///   - opened: the row the person came for. It never waits behind a line.
    func arrange(
        _ groups: [WorkspaceCapabilityGroup], isComplete: Bool = true,
        open: Set<String> = [], showsFolded: Bool = false, opened: String? = nil
    ) -> Arrangement {
        if isProvisional, used.isEmpty {
            order = []
            foldedGroups = []
            connectionOrder = [:]
            foldedConnections = [:]
        }
        isProvisional = !isComplete && used.isEmpty
        let known = Dictionary(groups.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for id in used.keys { used[id] = known[id] ?? used[id].map(Self.turnedOff) }

        if order.isEmpty {
            let on = groups.filter(\.item.isOn), off = groups.filter { !$0.item.isOn }
            order = (on + off).map(\.id)
            if off.count > Self.maximumOff { foldedGroups = Set(off.dropFirst(Self.maximumOff - 1).map(\.id)) }
        } else {
            let placed = Set(order)
            order += groups.map(\.id).filter { !placed.contains($0) }
        }

        let present = order.compactMap { known[$0] ?? used[$0] }
        // One that was turned on in another window is not hidden.
        let hidden = showsFolded ? [] : present.filter {
            foldedGroups.contains($0.id) && !$0.item.isOn && used[$0.id] == nil && !$0.holds(opened)
        }
        let hiddenIDs = Set(hidden.map(\.id))
        return Arrangement(
            sections: present.filter { !hiddenIDs.contains($0.id) }.map { section($0, isOpen: open.contains($0.id), opened: opened) },
            folded: hidden.count
        )
    }

    /// A row the person used stays on the page, also when turning it off takes
    /// it out of what the workspace has.
    func keep(_ group: WorkspaceCapabilityGroup) { used[group.id] = group }

    private func section(_ group: WorkspaceCapabilityGroup, isOpen: Bool, opened: String?) -> Section {
        var order = connectionOrder[group.id] ?? []
        var folded = foldedConnections[group.id] ?? []
        let placed = Set(order)
        let new = group.connections.filter { !placed.contains($0.id) }
        order += new.map(\.id)
        if placed.isEmpty {
            let others = new.filter { !$0.isHere }
            folded = others.count > Self.maximumOthers ? Set(others.map(\.id)) : []
        }
        (connectionOrder[group.id], foldedConnections[group.id]) = (order, folded)

        let known = Dictionary(group.connections.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let present = order.compactMap { known[$0] }
        let isOpen = isOpen || folded.contains { $0.uuidString == opened }
        let shown = present.filter { isOpen || $0.isHere || !folded.contains($0.id) }
        return Section(group: group, connections: shown, folded: present.count - shown.count)
    }

    private static func turnedOff(_ group: WorkspaceCapabilityGroup) -> WorkspaceCapabilityGroup {
        let item = group.item
        return WorkspaceCapabilityGroup(
            item: WorkspaceCapabilityFacts.Item(
                id: item.id, name: item.name, symbolName: item.symbolName, detail: item.detail,
                source: item.source, isOn: false, includes: item.includes
            ),
            connections: group.connections.map { connection in
                var off = connection
                off.isOn = false
                off.isDefault = false
                off.obstacle = nil
                return off
            }
        )
    }
}
