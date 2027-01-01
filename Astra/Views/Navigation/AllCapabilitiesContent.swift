import Foundation

/// One capability in the list, ready to draw.
struct AllCapabilitiesItem: Equatable, Identifiable, Sendable {
    /// What the row has at its end.
    enum Mark: Equatable, Sendable {
        case none
        /// Not used yet, and it needs a connection first.
        case setUp
        /// Not used yet, and it only has to be turned on somewhere.
        case turnOn
        case newVersion
        case needsYou
    }

    let id: String
    let name: String
    /// Empty when nobody wrote what it does.
    let summary: String
    /// Where it is used, or who made it.
    let line: String
    let logo: CapabilityMark
    let mark: Mark

    /// What VoiceOver reads after the name.
    var spokenLine: String {
        [summary, line, mark.accessibilityText ?? ""].filter { !$0.isEmpty }.joined(separator: ". ")
    }
}

struct AllCapabilitiesSection: Equatable, Identifiable, Sendable {
    enum Kind: String, Sendable { case yours, more }

    let kind: Kind
    let items: [AllCapabilitiesItem]
    var id: Kind { kind }

    var title: String {
        switch kind {
        case .yours: "Yours"
        case .more: "More to add"
        }
    }

    var detail: String {
        switch kind {
        case .yours: "Set up once here. Each workspace turns on what it needs."
        case .more: ""
        }
    }

    /// What an empty group says. Nil when it is left out.
    var emptyText: String? {
        switch kind {
        case .yours: "Nothing is on yet. Add one below, or turn it on in a workspace."
        case .more: nil
        }
    }
}

/// The list of "All capabilities", from the read model. Pure, and made once for
/// each change, never for each row.
enum AllCapabilitiesContent {
    static func sections(
        from entries: [CapabilityEntry], matching query: String = "", needsYou: Set<String> = []
    ) -> [AllCapabilitiesSection] {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let found = query.isEmpty ? entries : entries.filter { matches($0, query) }
        let yours = found.filter(\.isYours).map { item(for: $0, needsYou: needsYou) }
        let more = found.filter { !$0.isYours }.map { item(for: $0, needsYou: needsYou) }
        // A search shows only what it found. Without one, "Yours" says that it
        // is empty, so nobody looks for it.
        let keepsYours = !yours.isEmpty || (query.isEmpty && !more.isEmpty)
        return (keepsYours ? [AllCapabilitiesSection(kind: .yours, items: yours)] : [])
            + (more.isEmpty ? [] : [AllCapabilitiesSection(kind: .more, items: more)])
    }

    static func matches(_ entry: CapabilityEntry, _ query: String) -> Bool {
        ([entry.name, summary(of: entry), entry.detail] + entry.connections.flatMap { [$0.name, $0.address] })
            .contains { $0.localizedCaseInsensitiveContains(query) }
    }

    static func summary(of entry: CapabilityEntry) -> String {
        CapabilityGuide.guide(for: entry.package)?.summary ?? entry.detail
    }

    static func item(for entry: CapabilityEntry, needsYou: Set<String>) -> AllCapabilitiesItem {
        AllCapabilitiesItem(
            id: entry.id,
            name: entry.name,
            summary: summary(of: entry),
            line: line(for: entry),
            logo: CapabilityMark(capabilityID: entry.id, name: entry.name, symbolName: entry.symbolName),
            mark: needsYou.contains(entry.id) ? .needsYou
                : !entry.isYours ? (entry.accountKinds.isEmpty ? .turnOn : .setUp)
                : entry.newVersion != nil ? .newVersion : .none
        )
    }

    /// "2 connections · On in 4 workspaces". The number is about use now, so
    /// without the archived ones.
    static func line(for entry: CapabilityEntry) -> String {
        guard entry.isYours else { return "By \(maker(of: entry))" }
        if !entry.isInstalled { return "Its files are not on this Mac any more" }
        if !entry.accountKinds.isEmpty, entry.connections.isEmpty { return "Not set up" }
        let count = entry.connections.count
        let inUse = entry.onIn.count { !$0.isArchived }
        let parts = [
            count > 1 ? "\(count) connections" : "",
            inUse > 0 ? "On in \(workspaces(inUse))" : entry.onIn.isEmpty ? "Off in every workspace" : onlyArchived
        ]
        return parts.filter { !$0.isEmpty }.joined(separator: " · ")
    }

    /// Under the title of its page. What it does is not asked for when a person
    /// makes one, so it can be empty.
    static func pageLine(for entry: CapabilityEntry) -> String {
        ["By \(maker(of: entry))", summary(of: entry)].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    static let onlyArchived = "Only in archived workspaces"

    static func workspaces(_ count: Int) -> String { count == 1 ? "1 workspace" : "\(count) workspaces" }

    static func maker(of entry: CapabilityEntry) -> String {
        if isByYou(entry) { return "you" }
        return entry.source.isEmpty ? "an unknown author" : entry.source
    }

    private static let person: Set<String> = [NSFullUserName(), NSUserName()]

    /// The person made it: a new capability gets the name of who uses this Mac.
    /// One from a source has the name of that source, whoever wrote it.
    static func isByYou(_ entry: CapabilityEntry, you: Set<String> = person) -> Bool {
        !entry.source.isEmpty && entry.source == entry.package.author && you.contains(entry.source)
    }

    // MARK: Keyboard

    /// The one an arrow key moves to. `columns` is how many the page shows side
    /// by side: up and down keep the column, also between the two groups.
    static func moved(
        from id: String?, _ direction: Direction, columns: Int, in sections: [AllCapabilitiesSection]
    ) -> String? {
        let rows = sections.flatMap { Self.rows(of: $0.items.map(\.id), columns: max(columns, 1)) }
        guard let first = rows.first?.first else { return nil }
        guard let id, let row = rows.firstIndex(where: { $0.contains(id) }),
              let column = rows[row].firstIndex(of: id) else { return first }
        switch direction {
        case .left:
            if column > 0 { return rows[row][column - 1] }
            return row > 0 ? rows[row - 1].last : id
        case .right:
            if column + 1 < rows[row].count { return rows[row][column + 1] }
            return row + 1 < rows.count ? rows[row + 1][0] : id
        case .up: return row > 0 ? rows[row - 1][min(column, rows[row - 1].count - 1)] : id
        case .down: return row + 1 < rows.count ? rows[row + 1][min(column, rows[row + 1].count - 1)] : id
        }
    }

    enum Direction { case left, right, up, down }

    private static func rows(of ids: [String], columns: Int) -> [[String]] {
        stride(from: 0, to: ids.count, by: columns).map { Array(ids[$0..<min($0 + columns, ids.count)]) }
    }
}
