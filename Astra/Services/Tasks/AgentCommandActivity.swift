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

        /// The summary with the link the command named, for a provider.
        var contextSummary: String {
            summary + (url.map { " (\($0.absoluteString))" } ?? "")
        }
    }

    /// The open line lists this many entries; the rest are counted.
    static let maximumEntries = 12
    private static let maximumContextEntries = 6
    /// A `git` or `gh` command the local list did not clear usually reaches a
    /// remote, and ASTRA could not say which action it was. The closed line
    /// names it, so a push inside a longer command is never only a count.
    private static let remoteToolPrograms: Set<Substring> = ["git", "gh"]

    /// Where the line starts: after the item before it, or at the start of
    /// the loaded thread. Not its first command, which a long live run drops
    /// from the loaded history while the same stretch goes on; the line would
    /// be a new one on every command and close itself under the reader.
    let id: String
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

    /// - Parameter previousItemID: the conversation item right before the
    ///   stretch; nil when the loaded thread starts with it.
    init?(records: [ExternalActionRecord], after previousItemID: String?) {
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
        guard let last = records.last(where: { $0.observedCommand != nil }) else { return nil }
        let reachesOut: (Entry) -> Bool = { $0.url != nil || Self.namesARemoteTool($0.names) }
        let ordered = grouped.filter(\.failed)
            + grouped.filter { !$0.failed && reachesOut($0) }
            + grouped.filter { !$0.failed && !reachesOut($0) }
        let shown = Array(ordered.prefix(Self.maximumEntries))
        id = previousItemID.map { "after-\($0)" } ?? "leading"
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

    /// Every reach by name: "git push, example.com". Nil for a single
    /// command, whose summary already names it, unless it has a host to add.
    var reachSummary: String? {
        Self.summary(ofReaches: count == 1 ? reaches.filter { $0 != entries.first?.names } : reaches)
    }

    /// All of them: the closed line never counts a `git` or `gh` command or a
    /// web host away.
    static func summary(ofReaches reaches: [String]) -> String? {
        reaches.isEmpty ? nil : reaches.joined(separator: ", ")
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

    /// The line as one line of conversation context for a provider, with the
    /// links its commands named: which pull request, not only which host.
    var contextLine: String {
        guard count > 1 else {
            return title + (entries.first?.url.map { ": \($0.absoluteString)" } ?? "")
        }
        // The first few entries, and every later one that carries a link: a
        // host in the title does not say which pull request or which page.
        let listed = entries.enumerated()
            .filter { $0.offset < Self.maximumContextEntries || $0.element.url != nil }
            .map(\.element)
        let rest = entries.count - listed.count
        return "\(title): \(listed.map(\.contextSummary).joined(separator: ", "))"
            + (rest > 0 || omittedCommandCount > 0 ? " and more" : "")
    }
}
