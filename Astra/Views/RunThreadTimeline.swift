import Foundation
import ASTRACore

/// A run as the conversation reads it: what the agent said, in order, with
/// the work it did between two messages as one line.
///
/// A presentation value built from the run's own events. The messages are the
/// run's progress updates (`TaskRunOutputPresentation.progressMessages`); the
/// answer is not part of it and stays where the bubble shows it.
struct RunThreadTimeline: Equatable, Sendable {
    enum Segment: Identifiable, Equatable, Sendable {
        case narration(TaskRunProgressMessage)
        case activity(RunActivityLine)

        var id: String {
            switch self {
            case .narration(let message): "narration-\(message.id.uuidString)"
            case .activity(let line): "activity-\(line.id)"
            }
        }
    }

    let segments: [Segment]

    static let empty = RunThreadTimeline(segments: [])

    var isEmpty: Bool { segments.isEmpty }

    init(segments: [Segment]) {
        self.segments = segments
    }

    /// - Parameters:
    ///   - events: the run's events, oldest first.
    ///   - progressMessages: the run's updates. One that no event carries (an
    ///     older run's, read from its raw output) has no place in the order
    ///     and goes after the work.
    ///   - records: the task's external action records by event id.
    init(
        events: [TaskEventSnapshot],
        progressMessages: [TaskRunProgressMessage],
        records: [UUID: ExternalActionRecord]
    ) {
        let messagesByEventID = Dictionary(progressMessages.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var placed: Set<UUID> = []
        var segments: [Segment] = []
        var pending = RunActivityLine.Builder()
        var lineID = RunActivityLine.leadingID

        func flush() {
            if let line = pending.build(id: lineID) { segments.append(.activity(line)) }
            pending = RunActivityLine.Builder()
        }

        for event in events {
            if let message = messagesByEventID[event.id] {
                placed.insert(message.id)
                // Left out without ending the stretch of work it sits in.
                if Self.isBareAcknowledgement(message.text) { continue }
                flush()
                segments.append(.narration(message))
                lineID = RunActivityLine.id(after: message)
                continue
            }
            switch event.type {
            case "tool.use":
                pending.add(call: TaskToolCall(id: event.id, payload: event.payload))
            case "tool.result.failed":
                pending.addFailure()
            default:
                // Only a command ASTRA could not name is counted here; a named
                // action (a push, a pull request) has its own row in the thread.
                if let record = records[event.id], record.observedCommand != nil {
                    pending.add(record: record)
                }
            }
        }
        flush()
        segments.append(contentsOf: progressMessages
            .filter { !placed.contains($0.id) && !Self.isBareAcknowledgement($0.text) }
            .map(Segment.narration))
        self.segments = segments
    }

    /// A provider's one-word acknowledgement of a tool call, which the stream
    /// parser stored as an update of the agent's. It tells the reader nothing,
    /// so the conversation leaves it out; the run's details still list it.
    static func isBareAcknowledgement(_ text: String) -> Bool {
        text.trimmingCharacters(in: .whitespacesAndNewlines).caseInsensitiveCompare("success") == .orderedSame
    }
}

/// The work an agent did between two of its messages, as one line of the
/// conversation: "Read 4 files, ran 13 commands".
///
/// Closed, it states the counts, any failure, and any `git` or `gh` command or
/// web host a command reached. Open, it lists what was read, changed and run.
struct RunActivityLine: Equatable, Hashable, Sendable, Identifiable {
    /// In the order the closed line names them.
    enum Kind: Int, CaseIterable, Hashable, Sendable {
        case read, search, web, edit, command, other

        init(toolName: String) {
            switch ProviderToolSemantics.normalizedName(toolName) {
            case "bash", "run_command":
                self = .command
            case "read", "view_file", "readtoolcall":
                self = .read
            case "edit", "write", "multiedit", "edit_file", "write_file", "write_to_file",
                 "replace_file_content", "multi_replace_file_content", "edittoolcall", "notebookedit":
                self = .edit
            case "grep", "rg", "glob", "find", "ls", "list_dir", "grep_search", "find_by_name",
                 "codebase_search", "greptoolcall", "globtoolcall":
                self = .search
            case "webfetch", "web_fetch", "websearch", "web_search", "search_web", "read_url_content":
                self = .web
            default:
                self = .other
            }
        }

        /// Reads and edits are counted by file, the rest by call.
        var countsDistinctTargets: Bool { self == .read || self == .edit }

        func phrase(_ count: Int) -> String {
            switch self {
            case .read: "read \(count) \(count == 1 ? "file" : "files")"
            case .search: "searched \(count) \(count == 1 ? "time" : "times")"
            case .web: "opened \(count) web \(count == 1 ? "page" : "pages")"
            case .edit: "edited \(count) \(count == 1 ? "file" : "files")"
            case .command: "ran \(count) \(count == 1 ? "command" : "commands")"
            case .other: "used \(count) \(count == 1 ? "tool" : "tools")"
            }
        }
    }

    /// Calls of one kind on the same target.
    struct Entry: Equatable, Hashable, Sendable, Identifiable {
        /// The first such call's event.
        let id: UUID
        let kind: Kind
        /// A file name, the start of a command, or the tool's name.
        let label: String
        var count: Int
    }

    /// The open line lists this many entries; the rest are counted.
    static let maximumEntries = 12
    static let maximumLabelLength = 72

    /// Where the line starts in its run: after a message, or at the start of
    /// the run's loaded events. Not its first call, which a long live run
    /// drops from the loaded history while the same stretch goes on; the line
    /// would be a new one on every call and close itself under the reader.
    let id: String
    static let leadingID = "leading"
    static func id(after message: TaskRunProgressMessage) -> String { "after-\(message.id.uuidString)" }
    let counts: [Kind: Int]
    let failedCount: Int
    /// What the commands reached outside the machine (`AgentCommandActivity.reaches`).
    let reaches: [String]
    let entries: [Entry]
    /// Calls the entries leave out.
    let omittedCallCount: Int

    /// "Read 4 files, ran 13 commands".
    var summary: String {
        let phrases = Kind.allCases.compactMap { kind in counts[kind].map { kind.phrase($0) } }
        let joined = phrases.joined(separator: ", ")
        return joined.prefix(1).uppercased() + joined.dropFirst()
    }

    var failureSummary: String? {
        failedCount > 0 ? "\(failedCount) failed" : nil
    }

    var reachSummary: String? {
        AgentCommandActivity.summary(ofReaches: reaches)
    }

    /// The closed line in full: "Read 4 files, ran 13 commands, 1 failed · git push".
    var title: String {
        summary + (failureSummary.map { ", \($0)" } ?? "") + (reachSummary.map { " · \($0)" } ?? "")
    }

    /// Collects one stretch of a run.
    struct Builder {
        private var entries: [Entry] = []
        private var indexByKey: [String: Int] = [:]
        private var callCount = 0
        private var callCounts: [Kind: Int] = [:]
        private var failedCount = 0
        private var records: [ExternalActionRecord] = []

        mutating func add(call: TaskToolCall) {
            // ASTRA's own steps ("Running validation tests...") are not the agent's tools.
            guard call.rawPayload.hasPrefix("Using") else { return }
            let kind = Kind(toolName: call.toolName)
            let label = RunActivityLine.label(for: call, kind: kind)
            callCount += 1
            callCounts[kind, default: 0] += 1
            let key = "\(kind.rawValue)#\(label)"
            if let index = indexByKey[key] {
                entries[index].count += 1
            } else {
                indexByKey[key] = entries.count
                entries.append(Entry(id: call.id, kind: kind, label: label, count: 1))
            }
        }

        mutating func addFailure() {
            failedCount += 1
        }

        mutating func add(record: ExternalActionRecord) {
            records.append(record)
        }

        func build(id: String) -> RunActivityLine? {
            guard callCount > 0 else { return nil }
            var counts: [Kind: Int] = [:]
            for kind in Kind.allCases {
                let count = kind.countsDistinctTargets
                    ? entries.filter { $0.kind == kind }.count
                    : callCounts[kind] ?? 0
                if count > 0 { counts[kind] = count }
            }
            let shown = Array(entries.prefix(RunActivityLine.maximumEntries))
            return RunActivityLine(
                id: id,
                counts: counts,
                failedCount: failedCount,
                reaches: AgentCommandActivity(records: records, after: nil)?.reaches ?? [],
                entries: shown,
                omittedCallCount: callCount - shown.reduce(0) { $0 + $1.count }
            )
        }
    }

    /// What the open line calls a call: the file for a read or an edit, the
    /// start of a command, a search's pattern, otherwise the tool's name.
    static func label(for call: TaskToolCall, kind: Kind) -> String {
        guard let detail = call.detail, let value = argument(inDetail: detail) else { return call.toolName }
        let firstLine = value.split(whereSeparator: \.isNewline).first.map(String.init) ?? value
        switch kind {
        case .read, .edit:
            let name = (firstLine as NSString).lastPathComponent
            return name.isEmpty ? call.toolName : clipped(name)
        case .web:
            return URLComponents(string: firstLine)?.host ?? clipped(firstLine)
        case .command, .search:
            return clipped(firstLine)
        case .other:
            return call.toolName
        }
    }

    private static func clipped(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        return trimmed.count > maximumLabelLength ? String(trimmed.prefix(maximumLabelLength - 1)) + "…" : trimmed
    }

    /// In the order of preference when a call has several.
    private static let argumentNames = [
        "CommandLine", "command", "cmd", "pattern", "Query", "query",
        "AbsolutePath", "TargetFile", "file_path", "filePath", "path", "Url", "url"
    ]

    // Compiled once: a long run has thousands of calls.
    private static let argumentPattern = try? NSRegularExpression(
        pattern: "\"(" + argumentNames.joined(separator: "|") + ")\"\\s*:\\s*\"((?:[^\"\\\\]|\\\\.)*)"
    )
    private static let patchFilePattern = try? NSRegularExpression(pattern: #"\*\*\* (?:Add|Update|Delete) File: ([^\n]+)"#)

    /// A tool's detail is a path or a command as text, an argument object
    /// (possibly cut at the event's length), or a patch.
    private static func argument(inDetail detail: String) -> String? {
        let trimmed = detail.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let whole = NSRange(trimmed.startIndex..., in: trimmed)
        if trimmed.hasPrefix("*** Begin Patch") {
            guard let match = patchFilePattern?.firstMatch(in: trimmed, range: whole),
                  let range = Range(match.range(at: 1), in: trimmed) else { return nil }
            return trimmed[range].trimmingCharacters(in: .whitespaces)
        }
        guard trimmed.hasPrefix("{") else { return trimmed }
        var best: (rank: Int, value: String)?
        for match in argumentPattern?.matches(in: trimmed, range: whole) ?? [] {
            guard let nameRange = Range(match.range(at: 1), in: trimmed),
                  let valueRange = Range(match.range(at: 2), in: trimmed),
                  let rank = argumentNames.firstIndex(of: String(trimmed[nameRange])),
                  rank < best?.rank ?? Int.max else { continue }
            let value = String(trimmed[valueRange])
                .replacingOccurrences(of: "\\/", with: "/")
                .replacingOccurrences(of: "\\\"", with: "\"")
                .replacingOccurrences(of: "\\n", with: "\n")
            if !value.isEmpty { best = (rank, value) }
        }
        return best?.value
    }
}
