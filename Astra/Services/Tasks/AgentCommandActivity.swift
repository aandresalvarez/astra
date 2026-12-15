import Foundation

/// The shell commands an agent ran with its own tools in one stretch of an
/// Auto run, as the one line the chat shows for them.
///
/// A presentation value built from `ExternalActionRecord`s, which stay the
/// record of each command. A command ASTRA could name as an action (a push, a
/// pull request) is never counted here: it keeps its own row.
struct AgentCommandActivity: Equatable, Hashable, Sendable, Identifiable {
    /// Commands that ran the same programs with the same outcome and link.
    struct Entry: Equatable, Hashable, Sendable, Identifiable {
        /// The first such command's record.
        let id: UUID
        /// Program names only, as the record keeps them: "uv run, sed".
        let names: String
        let failed: Bool
        let url: URL?
        var count: Int

        var summary: String {
            names + (count > 1 ? " ×\(count)" : "") + (failed ? " (failed)" : "")
        }
    }

    /// The open line lists this many entries; the rest are counted.
    static let maximumEntries = 12
    private static let maximumContextEntries = 6
    private static let maximumNamedReaches = 3
    /// A `git` or `gh` command the local list did not clear usually reaches a
    /// remote, and ASTRA could not say which action it was. The closed line
    /// names it, so a push inside a longer command is never only a count.
    private static let remoteToolPrograms: Set<Substring> = ["git", "gh"]

    /// The first command's record, so the line keeps its identity while a
    /// live run adds commands to it.
    let id: UUID
    /// When the last command ran.
    let timestamp: Date
    let count: Int
    let failedCount: Int
    /// What the commands reached outside the machine, as far as their names
    /// and links say: `git` and `gh` commands by name, then web hosts.
    let reaches: [String]
    /// Failures first, then commands that reached out, then the rest.
    let entries: [Entry]
    /// Commands the entries leave out.
    let omittedCommandCount: Int

    init?(records: [ExternalActionRecord]) {
        struct Key: Hashable {
            let names: String
            let failed: Bool
            let url: URL?
        }
        var grouped: [Entry] = []
        var indexByKey: [Key: Int] = [:]
        var hosts: [String] = []
        var remoteTools: [String] = []
        var failedCount = 0
        var count = 0
        for record in records {
            guard let command = record.observedCommand else { continue }
            count += 1
            if command.failed { failedCount += 1 }
            if let host = record.url?.host, !hosts.contains(host) { hosts.append(host) }
            let names = command.names.replacingOccurrences(of: "`", with: "")
            if Self.namesARemoteTool(names), !remoteTools.contains(names) { remoteTools.append(names) }
            let key = Key(names: names, failed: command.failed, url: record.url)
            if let index = indexByKey[key] {
                grouped[index].count += 1
            } else {
                indexByKey[key] = grouped.count
                grouped.append(Entry(id: record.id, names: names, failed: command.failed, url: record.url, count: 1))
            }
        }
        guard let first = records.first(where: { $0.observedCommand != nil }),
              let last = records.last(where: { $0.observedCommand != nil }) else { return nil }
        let reachesOut: (Entry) -> Bool = { $0.url != nil || Self.namesARemoteTool($0.names) }
        let ordered = grouped.filter(\.failed)
            + grouped.filter { !$0.failed && reachesOut($0) }
            + grouped.filter { !$0.failed && !reachesOut($0) }
        let shown = Array(ordered.prefix(Self.maximumEntries))
        id = first.id
        timestamp = last.timestamp
        self.count = count
        self.failedCount = failedCount
        reaches = remoteTools + hosts
        entries = shown
        omittedCommandCount = count - shown.reduce(0) { $0 + $1.count }
    }

    /// "Ran 11 commands", or the programs of a single one: "Ran pdftotext".
    var summary: String {
        if count == 1, let entry = entries.first { return "Ran \(entry.names)" }
        return "Ran \(count) commands"
    }

    /// "1 failed"; "failed" for a single command; nil when all succeeded.
    var failureSummary: String? {
        guard failedCount > 0 else { return nil }
        return count == 1 ? "failed" : "\(failedCount) failed"
    }

    /// The first reaches by name and the rest counted: "git push, example.com
    /// and 2 more". Nil for a single command, whose summary already names it,
    /// unless it has a host to add.
    var reachSummary: String? {
        Self.summary(ofReaches: count == 1 ? reaches.filter { $0 != entries.first?.names } : reaches)
    }

    static func summary(ofReaches reaches: [String]) -> String? {
        guard !reaches.isEmpty else { return nil }
        let named = reaches.prefix(maximumNamedReaches).joined(separator: ", ")
        let rest = reaches.count - maximumNamedReaches
        return rest > 0 ? "\(named) and \(rest) more" : named
    }

    /// The closed line in full: "Ran 4 commands, 1 failed · git push, example.com".
    var title: String {
        summary + (failureSummary.map { ", \($0)" } ?? "") + (reachSummary.map { " · \($0)" } ?? "")
    }

    /// `names` is the record's list of programs: "git push, sed and 2 more".
    private static func namesARemoteTool(_ names: String) -> Bool {
        names.components(separatedBy: ", ").contains { name in
            guard let program = name.split(separator: " ").first else { return false }
            return remoteToolPrograms.contains(program)
        }
    }

    /// Opening the line adds something only when it stands for several
    /// commands or carries a link.
    var isExpandable: Bool {
        count > 1 || entries.contains { $0.url != nil }
    }

    /// The line as one line of conversation context for a provider.
    var contextLine: String {
        guard count > 1 else { return title }
        let listed = entries.prefix(Self.maximumContextEntries).map(\.summary).joined(separator: ", ")
        let rest = entries.count - Self.maximumContextEntries
        return "\(title): \(listed)" + (rest > 0 || omittedCommandCount > 0 ? " and more" : "")
    }
}
