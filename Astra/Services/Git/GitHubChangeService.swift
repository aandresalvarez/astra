import CryptoKit
import Darwin
import Foundation
import SwiftData
import ASTRAModels
import ASTRAPersistence
import HostControlToolSupport

/// One GitHub change an agent asked ASTRA to make, as the task's history keeps
/// it: what was asked for, and once it happened, where and on whose say.
///
/// `command` is the change's identity (`GitHubChangeHostControlOperations
/// .relayCommand`): the change, its target, and the digests of the files that
/// hold its text. Two records share it only when they would change the same
/// thing to the same text.
struct GitHubChangeRecord: Codable, Equatable {
    let command: String
    let change: String
    let repository: String
    let number: Int
    let threadID: String?
    let textFileName: String?
    let titleFileName: String?
    var url: String?
    var authorization: ExternalActionAuthorization?

    init(request: GitHubChangeRequest, url: String? = nil, authorization: ExternalActionAuthorization? = nil) {
        command = GitHubChangeHostControlOperations.relayCommand(for: request)
        change = request.change.rawValue
        repository = request.repository
        number = request.number
        threadID = request.threadID
        textFileName = request.text?.fileName
        titleFileName = request.title?.fileName
        self.url = url
        self.authorization = authorization
    }
}

enum GitHubChangeEventTypes {
    /// Asked for where the level asks first; nothing was sent.
    static let requested = "github.change.requested"
    /// The requests one permission card asks the user about.
    static let offered = "github.change.offered"
    static let dispatched = "github.change.dispatched"
    static let receipt = "github.change.receipt"
    /// Sent, and GitHub's answer could not be read: it may have happened.
    static let indeterminate = "github.change.indeterminate"
    /// Sent, and GitHub refused it: nothing changed.
    static let rejected = "github.change.rejected"
}

enum GitHubChangeError: LocalizedError, Equatable {
    /// Nothing was sent, and the agent can fix what is named.
    case invalid(String)
    /// GitHub, or `gh`, refused the change: nothing changed.
    case rejected(String)
    /// This exact change is already made.
    case alreadyMade(url: String?)
    /// Sent with no readable answer, now or by an earlier call. `repeatable`
    /// when making the change twice leaves what making it once does.
    case uncertain(repeatable: Bool)
    /// GitHub confirmed the change and ASTRA could not save its record.
    case receiptPersistenceFailed(url: String?)

    var isUncertain: Bool {
        switch self {
        case .uncertain, .receiptPersistenceFailed: true
        case .invalid, .rejected, .alreadyMade: false
        }
    }

    var errorDescription: String? {
        switch self {
        case .invalid(let message), .rejected(let message):
            return message
        case .alreadyMade(let url):
            return "ASTRA already made this exact change in this task" + (url.map { " (\($0))" } ?? "")
                + ". If the user wants it made again, write the text to a new file name and ask again."
        case .uncertain(repeatable: false):
            return "GitHub did not confirm this change, so it may or may not have been made, and ASTRA will not "
                + "send it again from this request. Read the pull request or issue: if the change is not there, "
                + "write the text to a file with a new name and ask again."
        case .uncertain(repeatable: true):
            return "GitHub did not confirm this change, so it may or may not have been made. Read the pull request "
                + "to see. Asking again is safe: making this change twice leaves the same result."
        case .receiptPersistenceFailed(let url):
            return "GitHub confirmed this change" + (url.map { " at \($0)" } ?? "")
                + ", but ASTRA could not save its record of it. It is made; do not ask again."
        }
    }
}

extension GitHubChangeRequest.Change {
    /// Making it twice leaves what making it once does. A comment or a reply
    /// made twice is two comments.
    var leavesSameResultWhenRepeated: Bool { self == .threadResolution || self == .pullRequestEdit }
}

/// Makes the GitHub change an agent asked for, through the user's `gh` login:
/// a comment, a review-thread reply or resolution, or a pull request's title
/// and description.
///
/// Whether to make it is not decided here. `BrokeredExternalActionHandler`
/// calls this once the task's level, or the user's answer to the permission
/// card, allows the change. What is decided here is that the change made is the
/// one that was named: the files still hold the bytes the agent asked about, a
/// thread belongs to the pull request the call named, and a change already
/// sent is not sent twice.
@MainActor
final class GitHubChangeService {
    static let maximumTextBytes = 256 * 1024
    static let maximumTitleBytes = 1024
    /// GitHub's limit for a comment or a description.
    static let maximumTextCharacters = 65_536
    static let maximumTitleCharacters = 256
    /// How long after the tool asked a change may still be first sent: the
    /// wait for the main actor and the checks before the change both count.
    /// The agent's call stops waiting after
    /// `BrokeredExternalActionBridge.defaultTimeoutSeconds` and is told the
    /// outcome is not known, so past this nothing is sent. What is left
    /// between the two covers writing the call's input and saving its record.
    static let longestCheckSeconds: TimeInterval = 180

    private let modelContext: ModelContext
    private let cli: any GitHubReviewCLI
    private let now: () -> Date
    /// Replaces the store's save when a test needs one to fail; the string is
    /// the save's operation name.
    private let save: ((AgentTask, ModelContext, String) throws -> Void)?

    init(
        modelContext: ModelContext,
        cli: any GitHubReviewCLI = NativeGitHubReviewCLI(),
        save: ((AgentTask, ModelContext, String) throws -> Void)? = nil,
        now: @escaping () -> Date = Date.init
    ) {
        self.modelContext = modelContext
        self.cli = cli
        self.save = save
        self.now = now
    }

    /// Records a change the agent asked for where the level asks first, so the
    /// run's end can ask the user about exactly it. Nothing is sent.
    func recordRequest(task: AgentTask, request: GitHubChangeRequest, run: TaskRun) throws {
        let event = TaskEvent.structuredPayloadEvent(
            task: task,
            type: GitHubChangeEventTypes.requested,
            payload: GitHubChangeRecord(request: request),
            run: run
        )
        modelContext.insert(event)
        do {
            try persist(task, operation: "github_change_requested")
        } catch {
            modelContext.delete(event)
            throw error
        }
    }

    /// Whether the run can still ask for a change or have one made. A run
    /// whose provider has returned keeps its running status until it is
    /// settled, so the time it completed is read as well.
    static func isOpen(_ run: TaskRun, task: AgentTask) -> Bool {
        run.status == .running && run.completedAt == nil && task.status != .cancelled
    }

    static let endedRunMessage = "The run that asked for this change has ended, so nothing was changed on GitHub."

    /// Makes the change and returns its receipt. `askedAt` is when the tool
    /// asked, which is when its caller started waiting; without it the wait
    /// is counted from here.
    func perform(
        task: AgentTask,
        request: GitHubChangeRequest,
        run: TaskRun,
        authorization: ExternalActionAuthorization,
        askedAt: Date? = nil
    ) async throws -> GitHubChangeRecord {
        let started = askedAt ?? now()
        let content = try Self.readContent(task: task, request: request)
        var record = GitHubChangeRecord(request: request, authorization: authorization)
        try Self.refuseRepeat(of: record, change: request.change, task: task)
        // `gh api` names its host and endpoint, so the folder only has to
        // exist. A checkout can be gone by now (a removed worktree), and a
        // `gh` that cannot start after the dispatch record is saved would read
        // as "may have happened"; the task folder is where the text was read.
        let taskFolder = TaskWorkspaceAccess(task: task).taskFolder
        var isDirectory: ObjCBool = false
        let repositoryPath = FileManager.default.fileExists(atPath: taskFolder, isDirectory: &isDirectory)
            && isDirectory.boolValue ? taskFolder : FileManager.default.temporaryDirectory.path
        if let threadID = request.threadID {
            try await verifyThread(threadID, request: request, repositoryPath: repositoryPath)
            // The check above waited on GitHub; a second call for the same
            // change may have been dispatched meanwhile.
            try Self.refuseRepeat(of: record, change: request.change, task: task)
        }
        // That wait, and the one for the main actor before this call began,
        // can outlast the agent's call and the run itself. Nothing has been
        // sent yet, so this is still a clean "not made".
        guard now().timeIntervalSince(started) < Self.longestCheckSeconds else {
            throw GitHubChangeError.rejected(
                "Checking this change with GitHub took too long, so nothing was changed. Ask again."
            )
        }
        guard Self.isOpen(run, task: task) else { throw GitHubChangeError.rejected(Self.endedRunMessage) }

        let call = try Self.call(for: request, content: content)
        let inputURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("astra-github-change-\(UUID().uuidString).json")
        try call.input.write(to: inputURL, options: [.atomic])
        defer { try? FileManager.default.removeItem(at: inputURL) }

        // Saved before anything is sent, so a change whose answer is lost is
        // known to have been sent, and is not sent again.
        let dispatchEvent = TaskEvent.structuredPayloadEvent(
            task: task, type: GitHubChangeEventTypes.dispatched, payload: record, run: run
        )
        modelContext.insert(dispatchEvent)
        do {
            try persist(task, operation: "github_change_dispatch")
        } catch {
            modelContext.delete(dispatchEvent)
            throw GitHubChangeError.invalid(
                "ASTRA could not record that it is about to make this change, so it did not make it "
                    + "(\(error.localizedDescription)). Ask again."
            )
        }

        let output: String
        do {
            output = try await cli.run(
                at: repositoryPath,
                arguments: call.arguments + ["--input", inputURL.path],
                label: call.label
            )
        } catch {
            let message = error.localizedDescription
            if Self.isDefiniteRefusal(message, graphQL: call.isGraphQL) {
                recordOutcome(GitHubChangeEventTypes.rejected, record, task: task, run: run, operation: "github_change_rejected")
                throw GitHubChangeError.rejected(Self.refusalText(message))
            }
            recordIndeterminate(record, task: task, run: run)
            throw GitHubChangeError.uncertain(repeatable: request.change.leavesSameResultWhenRepeated)
        }
        guard let url = Self.confirmedURL(in: output, request: request) else {
            recordIndeterminate(record, task: task, run: run)
            throw GitHubChangeError.uncertain(repeatable: request.change.leavesSameResultWhenRepeated)
        }

        record.url = url
        let receiptEvent = TaskEvent.structuredPayloadEvent(
            task: task, type: GitHubChangeEventTypes.receipt, payload: record, run: run
        )
        modelContext.insert(receiptEvent)
        do {
            try persist(task, operation: "github_change_receipt")
        } catch {
            // The dispatch record stands, so this change is not sent again.
            modelContext.delete(receiptEvent)
            throw GitHubChangeError.receiptPersistenceFailed(url: url)
        }
        return record
    }

    // MARK: - What was already sent

    /// A comment or a reply is made once: asking again would post it twice,
    /// so neither one already made nor one whose answer was lost is sent
    /// again. A resolution or an edit leaves the same result however often it
    /// is made, so it is never held back: a lost answer is settled by asking
    /// again.
    private static func refuseRepeat(of record: GitHubChangeRecord, change: GitHubChangeRequest.Change, task: AgentTask) throws {
        guard !change.leavesSameResultWhenRepeated, let latest = outcomes(of: record.command, task: task).last else { return }
        switch latest.type {
        case GitHubChangeEventTypes.rejected:
            return
        case GitHubChangeEventTypes.receipt:
            throw GitHubChangeError.alreadyMade(url: decoded(latest)?.url)
        default:
            throw GitHubChangeError.uncertain(repeatable: false)
        }
    }

    private static func outcomes(of command: String, task: AgentTask) -> [TaskEventRecord] {
        TaskHistoryRead.records(for: task, ofTypes: [
            GitHubChangeEventTypes.dispatched, GitHubChangeEventTypes.receipt,
            GitHubChangeEventTypes.indeterminate, GitHubChangeEventTypes.rejected
        ]).filter { decoded($0)?.command == command }
    }

    /// Why this request would not be sent, when it is a comment or a reply
    /// already made or already sent with no answer. Known before the user is
    /// asked, so they are not asked to allow what ASTRA would then refuse.
    static func repeatRefusal(of request: GitHubChangeRequest, task: AgentTask) -> GitHubChangeError? {
        do {
            try refuseRepeat(of: GitHubChangeRecord(request: request), change: request.change, task: task)
            return nil
        } catch {
            return error as? GitHubChangeError
        }
    }

    /// The commands that were sent and not refused, read once for a whole
    /// list: `refuseRepeat`'s answer for each, for a comment or a reply.
    static func sentCommands(task: AgentTask) -> Set<String> {
        var latest: [String: String] = [:]
        for record in TaskHistoryRead.records(for: task, ofTypes: [
            GitHubChangeEventTypes.dispatched, GitHubChangeEventTypes.receipt,
            GitHubChangeEventTypes.indeterminate, GitHubChangeEventTypes.rejected
        ]) {
            if let command = decoded(record)?.command { latest[command] = record.type }
        }
        return Set(latest.filter { $0.value != GitHubChangeEventTypes.rejected }.keys)
    }

    nonisolated static func decoded(_ event: TaskEventRecord) -> GitHubChangeRecord? {
        try? event.decodePayload(as: GitHubChangeRecord.self, decoder: TaskEventPayloadCodec.makeDecoder()).get()
    }

    private func recordIndeterminate(_ record: GitHubChangeRecord, task: AgentTask, run: TaskRun) {
        recordOutcome(
            GitHubChangeEventTypes.indeterminate, record, task: task, run: run,
            operation: "github_change_outcome_indeterminate"
        )
    }

    /// An outcome of a change already sent. The dispatch record is saved, so a
    /// save that fails here leaves the change held back rather than repeatable.
    private func recordOutcome(_ type: String, _ record: GitHubChangeRecord, task: AgentTask, run: TaskRun, operation: String) {
        let event = TaskEvent.structuredPayloadEvent(task: task, type: type, payload: record, run: run)
        modelContext.insert(event)
        do {
            try persist(task, operation: operation)
        } catch {
            modelContext.delete(event)
        }
    }

    private func persist(_ task: AgentTask, operation: String) throws {
        if let save {
            try save(task, modelContext, operation)
        } else {
            try WorkspacePersistenceCoordinator.saveAndAutoExportOrThrow(
                workspace: task.workspace,
                modelContext: modelContext,
                taskID: task.id,
                auditFields: ["operation": operation]
            )
        }
    }

    // MARK: - The text

    struct Content: Equatable {
        var text: String?
        var title: String?
    }

    /// The text the request names, read again from the task folder and held to
    /// the digests the broker read: the agent can rewrite a file between asking
    /// and the user's answer, and the change the user allowed is the one asked.
    static func readContent(task: AgentTask, request: GitHubChangeRequest) throws -> Content {
        let folder = TaskWorkspaceAccess(task: task).taskFolder
        guard !folder.isEmpty else {
            throw GitHubChangeError.invalid("This task has no task folder, so nothing was changed on GitHub.")
        }
        func read(_ named: GitHubChangeRequest.NamedText?, limit: Int) throws -> String? {
            guard let named else { return nil }
            guard GitHubChangeHostControlOperations.isTextFileName(named.fileName) else {
                throw GitHubChangeError.invalid("\(named.fileName) is not the name of a .md or .txt file in the task folder.")
            }
            let path = URL(fileURLWithPath: folder, isDirectory: true).appendingPathComponent(named.fileName).path
            guard let data = readBoundedRegularFile(atPath: path, limit: limit) else {
                throw GitHubChangeError.invalid(
                    "\(named.fileName) is not a regular file in the task folder that ASTRA can read, or it is too large."
                )
            }
            guard SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == named.contentDigest else {
                throw GitHubChangeError.invalid(
                    "\(named.fileName) changed after you asked for this change, so nothing was changed on GitHub. "
                        + "Ask again for the text it holds now."
                )
            }
            guard let text = String(data: data, encoding: .utf8) else {
                throw GitHubChangeError.invalid("\(named.fileName) is not UTF-8 text.")
            }
            return text
        }
        var content = Content()
        if let text = try read(request.text, limit: maximumTextBytes) {
            let trimmed = text.replacingOccurrences(of: #"\s+$"#, with: "", options: .regularExpression)
            // GitHub takes an empty description, and it clears the pull
            // request's. A comment or a reply needs text.
            guard request.change == .pullRequestEdit
                || !trimmed.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw GitHubChangeError.invalid("\(request.text?.fileName ?? "The text file") is empty.")
            }
            guard trimmed.count <= maximumTextCharacters else {
                throw GitHubChangeError.invalid(
                    "\(request.text?.fileName ?? "The text file") is longer than the \(maximumTextCharacters) characters GitHub accepts."
                )
            }
            content.text = trimmed
        }
        if let title = try read(request.title, limit: maximumTitleBytes) {
            let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed.count <= maximumTitleCharacters,
                  trimmed.rangeOfCharacter(from: .newlines) == nil,
                  trimmed.rangeOfCharacter(from: .controlCharacters) == nil else {
                throw GitHubChangeError.invalid(
                    "\(request.title?.fileName ?? "The title file") must hold the title on one line of at most "
                        + "\(maximumTitleCharacters) characters."
                )
            }
            content.title = trimmed
        }
        return content
    }

    /// Reads through one descriptor, opened without following a link and
    /// without blocking: the folder is agent-writable, so a check by path and a
    /// read by path could be answered by two different files.
    private static func readBoundedRegularFile(atPath path: String, limit: Int) -> Data? {
        let descriptor = path.withCString { open($0, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC) }
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        var status = stat()
        guard fstat(descriptor, &status) == 0, (status.st_mode & S_IFMT) == S_IFREG,
              status.st_size <= off_t(limit) else {
            return nil
        }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 16_384)
        while data.count <= limit {
            let count = buffer.withUnsafeMutableBytes { read(descriptor, $0.baseAddress, $0.count) }
            if count < 0 {
                if errno == EINTR { continue }
                return nil
            }
            if count == 0 { break }
            data.append(contentsOf: buffer.prefix(count))
        }
        // An empty file is read as empty, so the caller says "empty" and not
        // "not a file".
        return data.count > limit ? nil : data
    }

    // MARK: - The call

    struct Call {
        let arguments: [String]
        let input: Data
        let label: String
        let isGraphQL: Bool
    }

    static let replyMutation = "mutation($thread: ID!, $body: String!) { addPullRequestReviewThreadReply(input: "
        + "{pullRequestReviewThreadId: $thread, body: $body}) { comment { url } } }"
    static let resolveMutation = "mutation($thread: ID!) { resolveReviewThread(input: {threadId: $thread}) "
        + "{ thread { isResolved } } }"
    static let threadQuery = "query($thread: ID!) { node(id: $thread) { ... on PullRequestReviewThread "
        + "{ pullRequest { number repository { nameWithOwner } } } } }"

    /// The one `gh api` call a change is. Always github.com, always a fixed
    /// endpoint built from the validated repository and number, and the text
    /// only inside the JSON input: nothing the agent wrote is an argument.
    static func call(for request: GitHubChangeRequest, content: Content) throws -> Call {
        let host = ["--hostname", "github.com"]
        func graphQL(_ query: String, _ variables: [String: String], label: String) throws -> Call {
            Call(
                arguments: ["api", "graphql"] + host,
                input: try JSONSerialization.data(withJSONObject: ["query": query, "variables": variables]),
                label: label,
                isGraphQL: true
            )
        }
        switch request.change {
        case .comment:
            guard let text = content.text else { throw GitHubChangeError.invalid("A comment needs its text file.") }
            return Call(
                arguments: ["api", "repos/\(request.repository)/issues/\(request.number)/comments"] + host + ["--method", "POST"],
                input: try JSONSerialization.data(withJSONObject: ["body": text]),
                label: "Post requested GitHub comment",
                isGraphQL: false
            )
        case .pullRequestEdit:
            var fields: [String: String] = [:]
            if let title = content.title { fields["title"] = title }
            if let text = content.text { fields["body"] = text }
            guard !fields.isEmpty else { throw GitHubChangeError.invalid("An edit needs a title file, a text file, or both.") }
            return Call(
                arguments: ["api", "repos/\(request.repository)/pulls/\(request.number)"] + host + ["--method", "PATCH"],
                input: try JSONSerialization.data(withJSONObject: fields),
                label: "Edit GitHub pull request as requested",
                isGraphQL: false
            )
        case .threadReply:
            guard let text = content.text, let thread = request.threadID else {
                throw GitHubChangeError.invalid("A thread reply needs the thread's id and its text file.")
            }
            return try graphQL(replyMutation, ["thread": thread, "body": text], label: "Reply in GitHub review thread as requested")
        case .threadResolution:
            guard let thread = request.threadID else {
                throw GitHubChangeError.invalid("A thread resolution needs the thread's id.")
            }
            return try graphQL(resolveMutation, ["thread": thread], label: "Resolve GitHub review thread as requested")
        }
    }

    /// A thread id says nothing about where its thread lives, so GitHub is
    /// asked before anything is sent: the user is told a pull request, and the
    /// change must land on it.
    private func verifyThread(_ threadID: String, request: GitHubChangeRequest, repositoryPath: String) async throws {
        let inputURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("astra-github-thread-\(UUID().uuidString).json")
        try JSONSerialization.data(withJSONObject: ["query": Self.threadQuery, "variables": ["thread": threadID]])
            .write(to: inputURL, options: [.atomic])
        defer { try? FileManager.default.removeItem(at: inputURL) }
        let output: String
        do {
            output = try await cli.run(
                at: repositoryPath,
                arguments: ["api", "graphql", "--hostname", "github.com", "--input", inputURL.path],
                label: "Check GitHub review thread"
            )
        } catch {
            throw GitHubChangeError.rejected(
                "ASTRA could not read review thread \(threadID) on GitHub, so nothing was changed: "
                    + Self.refusalText(error.localizedDescription)
            )
        }
        guard let pullRequest = Self.object(output, at: ["data", "node", "pullRequest"]),
              let number = pullRequest["number"] as? Int,
              let repository = (pullRequest["repository"] as? [String: Any])?["nameWithOwner"] as? String else {
            throw GitHubChangeError.invalid("\(threadID) is not a pull request review thread. Take the id from pr review-threads.")
        }
        guard number == request.number, repository.caseInsensitiveCompare(request.repository) == .orderedSame else {
            throw GitHubChangeError.invalid(
                "Review thread \(threadID) belongs to \(repository)#\(number), not \(request.repository)#\(request.number). "
                    + "Nothing was changed."
            )
        }
    }

    // MARK: - GitHub's answer

    /// Where the change is, when GitHub's answer says it was made as asked;
    /// nil when the answer does not say so.
    static func confirmedURL(in output: String, request: GitHubChangeRequest) -> String? {
        let pullRequestURL = "https://github.com/\(request.repository)/pull/\(request.number)"
        switch request.change {
        case .comment:
            guard let root = object(output, at: []), let url = root["html_url"] as? String,
                  url.range(
                      of: #"^https://github\.com/[^/\s]+/[^/\s]+/(pull|issues)/\#(request.number)#issuecomment-[0-9]+$"#,
                      options: .regularExpression
                  ) != nil else { return nil }
            return url
        case .pullRequestEdit:
            guard let root = object(output, at: []), root["number"] as? Int == request.number,
                  let url = root["html_url"] as? String,
                  url.range(
                      of: #"^https://github\.com/[^/\s]+/[^/\s]+/pull/\#(request.number)$"#,
                      options: .regularExpression
                  ) != nil else { return nil }
            return url
        case .threadReply:
            guard let comment = object(output, at: ["data", "addPullRequestReviewThreadReply", "comment"]),
                  let url = comment["url"] as? String,
                  url.range(
                      of: #"^https://github\.com/[^/\s]+/[^/\s]+/pull/\#(request.number)#[A-Za-z0-9_-]+$"#,
                      options: .regularExpression
                  ) != nil else { return nil }
            return url
        case .threadResolution:
            guard let thread = object(output, at: ["data", "resolveReviewThread", "thread"]),
                  thread["isResolved"] as? Bool == true else { return nil }
            return pullRequestURL
        }
    }

    private static func object(_ output: String, at path: [String]) -> [String: Any]? {
        var value = try? JSONSerialization.jsonObject(with: Data(output.utf8))
        for key in path {
            value = (value as? [String: Any])?[key]
        }
        return value as? [String: Any]
    }

    /// Whether the change is known not to have been made. `gh api` reports a
    /// refusal as `gh: <message> (HTTP 4xx)`, or as a bare `gh: HTTP 4xx` when
    /// the answer carried no message, and a GraphQL error as `gh: <message>`;
    /// `error connecting to <host>` is `gh`'s report of a name that did not
    /// resolve, so nothing was sent. Anything else — a timeout, a dropped
    /// connection, a 5xx in either spelling — is not an answer, and the change
    /// may have been made.
    static func isDefiniteRefusal(_ message: String, graphQL: Bool) -> Bool {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        if lower.contains("gh) is not installed") || lower.contains("not authenticated")
            || lower.contains("gh auth login") || lower.contains("saml sso")
            || lower.hasPrefix("error connecting to ") {
            return true
        }
        guard lower.hasPrefix("gh: ") else { return false }
        // A status decides before anything else: a gateway's `HTTP 502` on a
        // GraphQL call is not a GraphQL error, and the reply may be posted.
        if let status = httpStatus(in: lower) { return (400..<500).contains(status) }
        guard graphQL else { return false }
        return !lower.contains("something went wrong") && !lower.contains("timed out") && !lower.contains("timeout")
    }

    /// The status in `gh api`'s report, lowercased: `gh: <message> (http 422)`,
    /// or `gh: http 502` when the answer carried no message of its own.
    private static func httpStatus(in lower: String) -> Int? {
        guard let match = lower.range(of: #"\(http [0-9]{3}\)|^gh: http [0-9]{3}\b"#, options: .regularExpression) else {
            return nil
        }
        return Int(lower[match].filter(\.isNumber))
    }

    /// `gh`'s words, bounded: they go to the agent and into the log.
    static func refusalText(_ message: String) -> String {
        let line = message.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        return line.count > 400 ? String(line.prefix(400)) + "…" : line
    }
}
