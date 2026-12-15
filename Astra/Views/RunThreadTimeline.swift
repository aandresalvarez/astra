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

    /// The run's unnamed commands as one line for a prompt (a recap, a
    /// routine): what they reached, how many failed, and their links. The
    /// thread counts these commands inside the run, so they are no
    /// conversation item of their own for a prompt to read.
    let commandContextLine: String?

    static let empty = RunThreadTimeline(segments: [])

    var isEmpty: Bool { segments.isEmpty }

    init(segments: [Segment]) {
        self.segments = segments
        commandContextLine = nil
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
        let messageKeys = Self.messageKeysByRow(in: events)
        let outcomes = OperationOutcomes(events: events)
        var placed: Set<UUID> = []
        var segments: [Segment] = []
        var pending = RunActivityLine.Builder()
        var lineID = RunActivityLine.leadingID
        // The row the last message ends with, while nothing has followed it.
        var openRow: (id: UUID, payloads: [String])?
        var observed: [ExternalActionRecord] = []

        func flush() {
            if let line = pending.build(id: lineID) { segments.append(.activity(line)) }
            pending = RunActivityLine.Builder()
        }

        for event in events {
            if let message = messagesByEventID[event.id] {
                placed.insert(message.id)
                // Left out without ending the stretch of work it sits in.
                if Self.isBareAcknowledgement(message.text) { continue }
                // A message longer than a row is stored as several rows. Set
                // one by one, a code fence or a table that crosses a row
                // boundary breaks; joined, it is the message the agent wrote.
                if let open = openRow, pending.isEmpty, case .narration(let first)? = segments.last,
                   Self.continues(event, after: open, messageKeys: messageKeys) {
                    let payloads = open.payloads + [event.payload]
                    // Joined as the answer's rows are, seam rules included.
                    let text = TaskRunAnswerPresentationPolicy.joinedResponsePayloads(payloads)
                    segments[segments.count - 1] = .narration(TaskRunProgressMessage(
                        id: first.id,
                        text: text.isEmpty ? first.text + message.text : text,
                        timestamp: first.timestamp
                    ))
                    openRow = (event.id, payloads)
                    continue
                }
                flush()
                segments.append(.narration(message))
                lineID = RunActivityLine.id(after: message)
                openRow = (event.id, [event.payload])
                continue
            }
            switch event.type {
            case "tool.use":
                pending.add(call: TaskToolCall(id: event.id, payload: event.payload), failed: outcomes.failedUseIDs.contains(event.id))
            case "tool.result.failed":
                // Counted here only when no operation record places it at its
                // call: a run recorded before those records, or a call whose
                // `tool.use` row was never seen.
                if outcomes.failedResultIDs.contains(event.id) || !outcomes.recordedResultIDs.contains(event.id) {
                    pending.addFailure()
                }
            default:
                // Only a command ASTRA could not name is counted here; a named
                // action (a push, a pull request) has its own row in the thread.
                if let record = records[event.id], record.observedCommand != nil {
                    pending.add(record: record)
                    observed.append(record)
                }
            }
        }
        flush()
        commandContextLine = AgentCommandActivity(records: observed, after: nil)?.contextLine
        segments.append(contentsOf: progressMessages
            .filter { !placed.contains($0.id) && !Self.isBareAcknowledgement($0.text) }
            .map(Segment.narration))
        self.segments = segments
    }

    /// Each `agent.response` row's message, from the run's `agent.message`
    /// records. They are written when the run's stream ends, so a run in
    /// progress, and one recorded before messages were keyed, has none.
    private static func messageKeysByRow(in events: [TaskEventSnapshot]) -> [UUID: String] {
        var keys: [UUID: String] = [:]
        for event in events where event.type == RunAnswerSelectionPolicy.messageRecordType {
            guard let data = event.payload.data(using: .utf8),
                  let record = try? JSONDecoder().decode(AssistantMessageRecord.self, from: data) else { continue }
            for row in record.rows { keys[row] = record.key }
        }
        return keys
    }

    /// Whether `row` goes on with the message `open` ends. With message
    /// records, exactly. Without them, by how rows are cut: a row that ends
    /// within a streamed piece of the row limit was closed by the limit, not
    /// by the message ending (the rule the answer's rows are joined by,
    /// `MarkdownRenderPreparation.joinChunks`).
    private static func continues(
        _ row: TaskEventSnapshot,
        after open: (id: UUID, payloads: [String]),
        messageKeys: [UUID: String]
    ) -> Bool {
        let openKey = messageKeys[open.id]
        let rowKey = messageKeys[row.id]
        if openKey != nil || rowKey != nil { return openKey == rowKey }
        let cap = TaskRunAnswerPresentationPolicy.conversationChunkCoalescingCap
        return (open.payloads.last?.count ?? 0) >= cap - rowLimitMargin
    }

    private static let rowLimitMargin = 64

    /// Which calls failed, from the run's `tool.operation` records. A call
    /// that failed without output, and a denied one, leave no
    /// `tool.result.failed` row; the record is the only place they show.
    private struct OperationOutcomes {
        var failedUseIDs: Set<UUID> = []
        /// Failed calls whose `tool.use` row is not among the events: never
        /// recorded, or dropped from the loaded history. Counted at the result.
        var failedResultIDs: Set<UUID> = []
        /// Result rows a record accounts for, so none is counted twice.
        var recordedResultIDs: Set<UUID> = []

        init(events: [TaskEventSnapshot]) {
            let useIDs = Set(events.lazy.filter { $0.type == "tool.use" }.map(\.id))
            for event in events where event.type == ToolOperationRecord.eventType {
                for operation in ToolOperationBatch.decode(from: event.payload)?.operations ?? [] {
                    if let result = operation.resultEventID { recordedResultIDs.insert(result) }
                    guard operation.outcome == .failed else { continue }
                    if let use = operation.useEventID, useIDs.contains(use) {
                        failedUseIDs.insert(use)
                    } else if let result = operation.resultEventID {
                        failedResultIDs.insert(result)
                    }
                }
            }
        }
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
        var label: String
        var count: Int
        var failed = false
    }

    /// A link one of the stretch's commands named: the pull request a longer
    /// command created, which has no row of its own in the thread.
    struct Link: Equatable, Hashable, Sendable, Identifiable {
        /// The command's record.
        let id: UUID
        /// The programs the command ran, as its record keeps them.
        let names: String
        let url: URL
    }

    /// The open line lists this many entries; the rest are counted.
    static let maximumEntries = 12
    static let maximumLinks = 6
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
    var links: [Link] = []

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
        /// Each entry's whole target: the path, the command, the address.
        private var targets: [String] = []
        private var indexByKey: [String: Int] = [:]
        private var callCount = 0
        private var callCounts: [Kind: Int] = [:]
        private var failedCount = 0
        private var records: [ExternalActionRecord] = []

        /// Nothing the line would show has been added.
        var isEmpty: Bool { callCount == 0 && failedCount == 0 && records.isEmpty }

        mutating func add(call: TaskToolCall, failed: Bool = false) {
            // ASTRA's own steps ("Running validation tests...") are not the agent's tools.
            guard call.rawPayload.hasPrefix("Using") else { return }
            if failed { failedCount += 1 }
            let kind = Kind(toolName: call.toolName)
            callCount += 1
            callCounts[kind, default: 0] += 1
            // One call, and one entry per target: a patch can change several files.
            let callTargets = RunActivityLine.targets(of: call, kind: kind)
            for (offset, target) in (callTargets.isEmpty ? [nil] : callTargets.map(Optional.some)).enumerated() {
                // By the whole target, not the label: two files of the same
                // name in different folders are two files.
                let key = "\(kind.rawValue)#\(target ?? "tool:\(call.toolName)")"
                if let index = indexByKey[key] {
                    entries[index].count += 1
                    if failed { entries[index].failed = true }
                } else {
                    indexByKey[key] = entries.count
                    targets.append(target ?? "")
                    entries.append(Entry(
                        id: Self.entryID(call.id, offset: offset),
                        kind: kind,
                        label: RunActivityLine.label(forTarget: target, kind: kind, toolName: call.toolName),
                        count: 1, failed: failed
                    ))
                }
            }
        }

        /// The call's own id for its first target. A further file of the
        /// same patch needs one of its own, the same on every rebuild.
        private static func entryID(_ id: UUID, offset: Int) -> UUID {
            guard offset > 0 else { return id }
            var bytes = id.uuid
            withUnsafeMutableBytes(of: &bytes) { raw in
                raw[15] = raw[15] &+ UInt8(truncatingIfNeeded: offset)
                raw[14] = raw[14] &+ UInt8(truncatingIfNeeded: offset >> 8)
            }
            return UUID(uuid: bytes)
        }

        mutating func addFailure() {
            failedCount += 1
        }

        mutating func add(record: ExternalActionRecord) {
            records.append(record)
        }

        func build(id: String) -> RunActivityLine? {
            // A command whose `tool.use` row left the loaded history still has
            // its record, and a failure can come with no call at all (Codex
            // reports a failed file change only by its result). The thread
            // shows neither anywhere else.
            guard callCount > 0 || !records.isEmpty || failedCount > 0 else { return nil }
            var counts: [Kind: Int] = [:]
            for kind in Kind.allCases {
                let count = kind.countsDistinctTargets
                    ? entries.filter { $0.kind == kind }.count
                    : callCounts[kind] ?? 0
                if count > 0 { counts[kind] = count }
            }
            // Each record is one command: more records than loaded command
            // calls are commands whose call row is not loaded.
            if records.count > counts[.command] ?? 0 { counts[.command] = records.count }
            if counts.isEmpty { counts[.other] = failedCount }
            var shown = Array(entries.prefix(RunActivityLine.maximumEntries))
            // Files of the same name are told apart by their folder.
            let fileLabels = shown.filter(\.kind.countsDistinctTargets).map(\.label)
            let repeated = Set(fileLabels.filter { label in fileLabels.filter { $0 == label }.count > 1 })
            for index in shown.indices where shown[index].kind.countsDistinctTargets && repeated.contains(shown[index].label) {
                let folderAndName = (targets[index] as NSString).pathComponents.suffix(2).joined(separator: "/")
                shown[index].label = RunActivityLine.clipped(folderAndName)
            }
            var links: [Link] = []
            for record in records {
                guard let url = record.url, let command = record.observedCommand,
                      !links.contains(where: { $0.url == url }) else { continue }
                links.append(Link(id: record.id, names: command.names.replacingOccurrences(of: "`", with: ""), url: url))
            }
            return RunActivityLine(
                id: id,
                counts: counts,
                failedCount: failedCount,
                reaches: AgentCommandActivity(records: records, after: nil)?.reaches ?? [],
                entries: shown,
                omittedCallCount: entries.dropFirst(RunActivityLine.maximumEntries).reduce(0) { $0 + $1.count },
                links: Array(links.prefix(RunActivityLine.maximumLinks))
            )
        }
    }

    /// What a call acted on, whole: the path, the command, the pattern, the
    /// address; every file of a patch. Empty when the call does not say, and
    /// for a tool of no known kind.
    static func targets(of call: TaskToolCall, kind: Kind) -> [String] {
        guard kind != .other, let detail = call.detail else { return [] }
        let trimmed = detail.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("*** Begin Patch") else { return argument(inDetail: detail).map { [$0] } ?? [] }
        var files: [String] = []
        for match in patchFilePattern?.matches(in: trimmed, range: NSRange(trimmed.startIndex..., in: trimmed)) ?? [] {
            guard let range = Range(match.range(at: 1), in: trimmed) else { continue }
            let file = trimmed[range].trimmingCharacters(in: .whitespaces)
            if !file.isEmpty, !files.contains(file) { files.append(file) }
        }
        return files
    }

    static func target(of call: TaskToolCall, kind: Kind) -> String? {
        targets(of: call, kind: kind).first
    }

    /// What the open line calls a target: the file for a read or an edit, the
    /// start of a command, a search's pattern, otherwise the tool's name.
    static func label(forTarget target: String?, kind: Kind, toolName: String) -> String {
        guard let target else { return toolName }
        let firstLine = target.split(whereSeparator: \.isNewline).first.map(String.init) ?? target
        switch kind {
        case .read, .edit:
            let name = (firstLine as NSString).lastPathComponent
            return name.isEmpty ? toolName : clipped(name)
        case .web:
            return URLComponents(string: firstLine)?.host ?? clipped(firstLine)
        case .command, .search:
            return clipped(firstLine)
        case .other:
            return toolName
        }
    }

    static func label(for call: TaskToolCall, kind: Kind) -> String {
        label(forTarget: target(of: call, kind: kind), kind: kind, toolName: call.toolName)
    }

    fileprivate static func clipped(_ text: String) -> String {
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
