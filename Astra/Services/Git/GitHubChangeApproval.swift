import CryptoKit
import Foundation
import SwiftData
import ASTRACore
import ASTRALogging
import ASTRAModels
import ASTRAPersistence
import HostControlToolSupport

/// The changes one permission card asked the user about. A change is allowed
/// in a level that asks only when a card naming it was approved, so the card's
/// contents are kept, not inferred from what the run holds later.
struct GitHubChangeOfferRecord: Codable, Equatable {
    let requestID: String
    /// One `GitHubChangeRecord.command` per change, in the order asked.
    let commands: [String]

    /// What the card asks to allow: every change, as one command.
    var approvalCommand: String {
        commands.joined(separator: GitHubChangeHostControlOperations.commandSeparator)
    }
}

extension GitHubChangeRequest.Change {
    var externalActionKind: ExternalActionKind {
        switch self {
        case .comment: .githubComment
        case .threadReply: .githubThreadReply
        case .threadResolution: .githubThreadResolution
        case .pullRequestEdit: .githubPullRequestEdit
        }
    }
}

/// Where a level asks first, how the user is asked about the GitHub changes an
/// agent requested, and how their answer is recognized.
///
/// The agent's call cannot wait for a person, so it is answered at once with
/// "the user will be asked" and recorded (`GitHubChangeService.recordRequest`).
/// When the run ends its requests become one standard permission card. The
/// card asks about a command — the changes' own relay commands, joined — so the
/// approval is an ordinary one-time shell grant naming that exact command,
/// content digests included, and the continuation run it starts holds it.
/// When the agent repeats a call there, `isApproved` finds the card that named
/// the change and the grant that approved the card. Nothing else allows it: not
/// a pattern grant, not a change with the same target and other text.
@MainActor
enum GitHubChangeApproval {
    static let requestIDPrefix = "github-change:"
    /// What one card asks about. A call for one more is refused, with the
    /// reason, until the user has answered (`hasRoom`).
    static let maximumChangesPerRequest = 20
    static let reason = "This task's permission level asks before ASTRA changes anything on GitHub."

    static func isApproved(_ request: GitHubChangeRequest, task: AgentTask, grants: [PermissionGrant]) -> Bool {
        guard !grants.isEmpty else { return false }
        let command = GitHubChangeHostControlOperations.relayCommand(for: request)
        let held = Set(grants)
        return TaskHistoryRead.records(for: task, ofTypes: [GitHubChangeEventTypes.offered]).contains { record in
            guard let offer = decodedOffer(record), offer.commands.contains(command) else { return false }
            let needed = contentGrants(forApprovalCommand: offer.approvalCommand)
            return !needed.isEmpty && Set(needed).isSubset(of: held)
        }
    }

    /// The changes the next card asks about, in the order asked: those an
    /// open card still asks about, then this run's own.
    ///
    /// A card belongs to the run that left it and stops being answerable when
    /// a later run starts. Another card on the same run does exactly that: a
    /// `git push` the level also asks about is answered first and continues the
    /// turn. So an open card's changes move to the newest run's card rather
    /// than stay behind one that can no longer be allowed. Only within the
    /// turn: once the user has written something new, an unanswered card is
    /// theirs to have left, and it is not carried.
    ///
    /// A change is waiting only while it can still be made as asked: its
    /// files still hold the text it was asked with, and it is not a comment or
    /// a reply that was sent already. The card names what allowing it would
    /// make.
    static func pendingCommands(task: AgentTask, run: TaskRun) -> [String] {
        askedCommands(task: task, run: run).filter { command in
            guard let target = GitHubChangeHostControlOperations.targets(inCommand: command)?.first else { return false }
            return (try? GitHubChangeService.readContent(task: task, request: request(for: target))) != nil
        }
    }

    /// The changes asked for and neither made nor let go, whatever their
    /// files hold now: those an open card still asks about within the turn,
    /// then this run's own, without a comment or a reply sent already.
    private static func askedCommands(task: AgentTask, run: TaskRun) -> [String] {
        var commands: [String] = []
        let sent = GitHubChangeService.sentCommands(task: task)
        func add(_ command: String) {
            guard !commands.contains(command),
                  let targets = GitHubChangeHostControlOperations.targets(inCommand: command), targets.count == 1,
                  targets[0].change.leavesSameResultWhenRepeated || !sent.contains(command) else {
                return
            }
            commands.append(command)
        }
        let offers = TaskHistoryRead.records(for: task, ofTypes: [GitHubChangeEventTypes.offered]).compactMap(decodedOffer)
        for open in openCards(for: task) where !userWroteSince(open, task: task) {
            offers.last { $0.requestID == open.requestID }?.commands.forEach(add)
        }
        for record in TaskHistoryRead.records(for: task, ofTypes: [GitHubChangeEventTypes.requested])
        where record.runID == run.id {
            if let command = GitHubChangeService.decoded(record)?.command { add(command) }
        }
        return commands
    }

    /// The file this request names that a change still waiting named with
    /// other text: an earlier request of the run, or one an earlier run's
    /// open card carries. The file holds one text, so the earlier change can
    /// no longer be made as asked, and one card cannot name both: twelve
    /// replies written one after another into `reply.md` would reach the user
    /// as one.
    static func fileNamedWithOtherText(by request: GitHubChangeRequest, task: AgentTask, run: TaskRun) -> String? {
        let named = [request.text, request.title].compactMap { $0 }
        guard !named.isEmpty else { return nil }
        for command in askedCommands(task: task, run: run) {
            guard let target = GitHubChangeHostControlOperations.targets(inCommand: command)?.first else { continue }
            for (fileName, digest) in [
                (target.textFileName, target.expectedTextDigest), (target.titleFileName, target.expectedTitleDigest)
            ] {
                guard let fileName, let digest else { continue }
                if named.contains(where: {
                    $0.fileName.caseInsensitiveCompare(fileName) == .orderedSame && $0.contentDigest != digest
                }) {
                    return fileName
                }
            }
        }
        return nil
    }

    /// Whether this change can still be asked about in the run's card. A
    /// waiting change keeps its place whatever its file holds now: the text
    /// can be put back before the run ends, and the card asks about it again.
    static func hasRoom(for request: GitHubChangeRequest, task: AgentTask, run: TaskRun) -> Bool {
        let asked = askedCommands(task: task, run: run)
        return asked.count < maximumChangesPerRequest
            || asked.contains(GitHubChangeHostControlOperations.relayCommand(for: request))
    }

    /// Turns the changes waiting for the user into one permission card, bound
    /// to the run so that allowing it continues the turn. Returns how many
    /// changes the card names.
    @discardableResult
    static func offerPendingRequests(task: AgentTask, run: TaskRun, modelContext: ModelContext) -> Int {
        guard task.status != .cancelled else { return 0 }
        let open = openCards(for: task)
        let pending = pendingCommands(task: task, run: run)
        guard !pending.isEmpty || !open.isEmpty else { return 0 }
        // The user can have moved on from this turn already: a message sent
        // while the run was going, or a turn queued behind it. "Allow once"
        // asks `isCurrent` and would continue nothing, so a turn they left
        // gets no card, and one still open is closed.
        let continuation = TaskPermissionContinuation.capture(task: task, run: run, modelContext: modelContext)
        let current = (try? TaskPermissionContinuation.isCurrent(continuation, task: task, modelContext: modelContext)) ?? true
        let commands = current ? Array(pending.prefix(maximumChangesPerRequest)) : []
        var offer: GitHubChangeOfferRecord?
        var payload: String?
        if !commands.isEmpty {
            let digest = SHA256.hash(data: Data((run.id.uuidString + commands.joined(separator: "\n")).utf8))
            let asked = GitHubChangeOfferRecord(
                requestID: requestIDPrefix + digest.prefix(8).map { String(format: "%02x", $0) }.joined(),
                commands: commands
            )
            // Asked already, by an earlier pass over this same run.
            guard !open.contains(where: { $0.requestID == asked.requestID }) else { return commands.count }
            let request = PermissionRequest.shell(command: asked.approvalCommand, toolName: "Bash")
            let grants = PermissionBroker.approvalGrants(for: request)
            guard grants.contains(where: ShellCommandRiskClassifier.isContentGrant) else {
                // No grant would name these changes, so allowing the card could
                // not allow them. Nothing is offered rather than a card that lies.
                AppLogger.audit(.runtimeMCPPolicy, category: "Worker", taskID: task.id, fields: [
                    "operation": "github_change_offer_unapprovable",
                    "run_id": run.id.uuidString,
                    "count": String(commands.count)
                ], level: .error)
                return 0
            }
            offer = asked
            payload = TaskPermissionContinuation.attach(
                PermissionBroker.approvalPayloadString(
                    providerID: TaskPermissionContinuation.runtime(forRunID: run.id, task: task),
                    request: request,
                    reason: reason,
                    grants: grants,
                    requestID: asked.requestID
                ),
                continuation: continuation
            )
        }
        // A card an earlier run left cannot be allowed once this run exists.
        // Its changes are on the new card when they were carried, and the dock
        // shows one card either way.
        let replaced = open.filter {
            $0.requestID != offer?.requestID && ($0.runID != run.id || offer != nil || !current)
        }
        guard offer != nil || !replaced.isEmpty else { return 0 }
        for card in replaced {
            TaskRuntimePermissionOpenRequestStore.resolveOpenRequest(requestID: card.requestID, task: task)
            modelContext.insert(TaskEvent(
                task: task,
                eventType: TaskEventTypes.Tool.permissionRequestResolved,
                payload: PermissionRequestResolution(
                    requestID: card.requestID, approved: false, toolName: "Replaced GitHub change request"
                ).payloadString,
                run: run
            ))
        }
        if let offer, let payload {
            modelContext.insert(TaskEvent.structuredPayloadEvent(
                task: task, type: GitHubChangeEventTypes.offered, payload: offer, run: run
            ))
            TaskRuntimePermissionOpenRequestStore.recordOpenRequest(payload: payload, task: task)
            modelContext.insert(TaskEvent(
                task: task,
                eventType: TaskEventTypes.Tool.permissionApprovalRequested,
                payload: payload,
                run: run
            ))
        }
        // Saved here for the reason the staged connector writes are
        // (`RunBoundaryDiscovery`): the agent has been told the user will be
        // asked, and settlement can run for minutes before its own save.
        let persisted = WorkspacePersistenceCoordinator.saveAndAutoExport(
            workspace: task.workspace,
            modelContext: modelContext,
            taskID: task.id,
            auditFields: ["operation": "github_change_offered", "count": String(commands.count)]
        )
        AppLogger.audit(.runtimeMCPPolicy, category: "Worker", taskID: task.id, fields: [
            "operation": "github_change_offered",
            "run_id": run.id.uuidString,
            "count": String(commands.count),
            "replaced": String(replaced.count),
            "persisted": String(persisted)
        ], level: persisted ? .info : .error)
        return commands.count
    }

    /// The request a recorded command stands for: every command names its
    /// files with their digests (`targets(inCommand:)`).
    private static func request(for target: GitHubChangeHostControlOperations.Target) -> GitHubChangeRequest {
        func named(_ fileName: String?, _ digest: String?) -> GitHubChangeRequest.NamedText? {
            guard let fileName, let digest else { return nil }
            return GitHubChangeRequest.NamedText(fileName: fileName, contentDigest: digest)
        }
        return GitHubChangeRequest(
            change: target.change,
            repository: target.repository,
            number: target.number,
            threadID: target.threadID,
            text: named(target.textFileName, target.expectedTextDigest),
            title: named(target.titleFileName, target.expectedTitleDigest)
        )
    }

    /// An open permission card that asks about GitHub changes.
    private struct OpenCard {
        let requestID: String
        let runID: UUID?
        let sourceEventID: UUID?
    }

    private static func openCards(for task: AgentTask) -> [OpenCard] {
        TaskRuntimePermissionOpenRequestStore.openRequestPayloads(for: task).compactMap { payload in
            guard let approval = PermissionApprovalEventPayload.decoded(from: payload),
                  let requestID = approval.requestID, requestID.hasPrefix(requestIDPrefix) else { return nil }
            return OpenCard(
                requestID: requestID,
                runID: approval.continuation?.runID,
                sourceEventID: approval.continuation?.sourceEventID
            )
        }
    }

    /// Whether the user has written since the run that left this card began:
    /// the sign `TaskPermissionContinuation.isCurrent` reads as "moved on".
    private static func userWroteSince(_ card: OpenCard, task: AgentTask) -> Bool {
        guard let started = TaskHistoryRead.runs(for: task).first(where: { $0.id == card.runID })?.startedAt else {
            return true
        }
        return TaskHistoryRead.records(for: task, ofTypes: ["user.message"]).contains {
            $0.id != card.sourceEventID && $0.timestamp > started
        }
    }

    /// The grants that name an approval command's exact content. The pattern
    /// grant beside them matches any change, so it never counts.
    nonisolated static func contentGrants(forApprovalCommand command: String) -> [PermissionGrant] {
        PermissionBroker.approvalGrants(for: .shell(command: command, toolName: "Bash"))
            .filter(ShellCommandRiskClassifier.isContentGrant)
    }

    /// What the continuation run is told when the card it answers asked about
    /// GitHub changes, in place of the standard message for a shell approval.
    /// That one names a command to start shell calls with; the agent's way to
    /// these changes is the GitHub tool call it already made, on either
    /// transport, one call per change. Nil for any other card.
    nonisolated static func resumeMessage(approvedPayload payload: String) -> String? {
        guard case .shell(let command, _)? = PermissionApprovalEventPayload.decoded(from: payload)?.request else {
            return nil
        }
        return GitHubChangeApprovalText(command: command)?.resumeMessage
    }

    private static func decodedOffer(_ record: TaskEventRecord) -> GitHubChangeOfferRecord? {
        try? record.decodePayload(as: GitHubChangeOfferRecord.self, decoder: TaskEventPayloadCodec.makeDecoder()).get()
    }
}

/// A permission card's words for GitHub changes, read from the command the
/// card asks about. The command is made only of validated words — a repository,
/// a number, file names, digests — so nothing an agent wrote reaches the card
/// as prose, and the text of a comment is never copied into the permission
/// record: it stays in its file, which the card names.
struct GitHubChangeApprovalText: Hashable, Sendable {
    let title: String
    let body: String
    /// Lower-case first word: the card and the notice put their own lead-in before it.
    let check: String
    let resumeMessage: String

    init?(command: String) {
        guard command.hasPrefix("astra-host-control github \(GitHubChangeHostControlOperations.operationOption) "),
              let targets = GitHubChangeHostControlOperations.targets(inCommand: command) else { return nil }
        let phrases = Self.phrases(for: targets)
        let list = phrases.joined(separator: "; ")
        if targets.count == 1 {
            title = "GitHub change needs permission"
            body = "The agent asked ASTRA to \(list)."
            resumeMessage = Self.resumeLead + " for the GitHub change you asked ASTRA to make: \(list). Continue "
                + "the original task from where it stopped. Make the change now by repeating the same GitHub tool "
                + "call, with the same operation, repository, number, thread and files; ASTRA makes it this time. "
                + "Do not rewrite the files first, and do not make the change with gh or another tool."
        } else {
            title = "\(targets.count) GitHub changes need permission"
            body = "The agent asked ASTRA to make \(targets.count) changes on GitHub: \(list)."
            resumeMessage = Self.resumeLead + " for the \(targets.count) GitHub changes you asked ASTRA to make: "
                + "\(list). Continue the original task from where it stopped. Make them now by repeating the same "
                + "GitHub tool calls, one call per change, with the same operations, repositories, numbers, threads "
                + "and files; ASTRA makes each change this time. Do not rewrite the files first, do not join the "
                + "calls into one command, and do not make the changes with gh or another tool."
        }
        check = "allow only if you asked for this. ASTRA makes exactly what is named here with your GitHub CLI login, "
            + "and only while each file still holds the text it held when the agent asked. The files are in the "
            + "task folder if you want to read them first."
    }

    /// How every resume message for an allowed card begins. The thread and the
    /// lifecycle recognize a generated resume prompt by these words
    /// (`isRuntimePermissionResumePrompt`), so it is never shown, or sent
    /// again, as something the user wrote.
    static let resumeLead = "ASTRA approved one-time runtime permission"

    /// One phrase per kind of change on one pull request or issue, so twelve
    /// thread replies read as one line and not twelve.
    static func phrases(for targets: [GitHubChangeHostControlOperations.Target]) -> [String] {
        var order: [String] = []
        var groups: [String: [GitHubChangeHostControlOperations.Target]] = [:]
        for target in targets {
            let key = target.change == .pullRequestEdit
                ? UUID().uuidString
                : "\(target.change.rawValue) \(target.repository.lowercased()) \(target.number)"
            if groups[key] == nil { order.append(key) }
            groups[key, default: []].append(target)
        }
        return order.compactMap { groups[$0] }.map(phrase)
    }

    private static func phrase(for group: [GitHubChangeHostControlOperations.Target]) -> String {
        guard let first = group.first else { return "" }
        let place = "\(first.repository)#\(first.number)"
        let files = group.compactMap(\.textFileName).joined(separator: ", ")
        let many = group.count > 1
        switch first.change {
        case .comment:
            return many
                ? "post \(group.count) comments on \(place) with the text in \(files)"
                : "comment on \(place) with the text in \(files)"
        case .threadReply:
            return many
                ? "reply in \(group.count) review threads on pull request \(place) with the text in \(files)"
                : "reply in a review thread on pull request \(place) with the text in \(files)"
        case .threadResolution:
            return many
                ? "resolve \(group.count) review threads on pull request \(place)"
                : "resolve a review thread on pull request \(place)"
        case .pullRequestEdit:
            switch (first.titleFileName, first.textFileName) {
            case let (title?, text?):
                return "change the title and description of pull request \(place) to the text in \(title) and \(text)"
            case let (title?, nil):
                return "change the title of pull request \(place) to the text in \(title)"
            case let (nil, text?):
                return "change the description of pull request \(place) to the text in \(text)"
            case (nil, nil):
                return "edit pull request \(place)"
            }
        }
    }
}
