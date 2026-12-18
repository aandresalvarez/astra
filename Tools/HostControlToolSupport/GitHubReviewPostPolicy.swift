import CryptoKit
import Foundation
import MCPServerKit

/// The names the GitHub review request answers to, read by the broker, the
/// `astra-host-control` parser, the app's shell policy for CLI-relay runtimes,
/// and the app's own review-file rule, so the four cannot disagree about which
/// file a request may name.
public enum GitHubReviewHostControlOperations {
    public static let postReview = "post_review"
    public static let reviewFileKey = "review_file"
    /// The CLI relay's spelling: `astra-host-control github --post-review NAME`.
    public static let postReviewOption = "--post-review"

    /// A review file's name: `github_review.json`, or `pr<NUMBER>_review.json`
    /// with an optional `_<suffix>` for a later, separate review.
    public static func isReviewFileName(_ name: String) -> Bool {
        let lower = name.lowercased()
        return lower == "github_review.json"
            || lower.range(of: #"^pr[0-9]+_review(?:_[a-z0-9-]+)?\.json$"#, options: .regularExpression) != nil
    }

    /// What a review file must be called, for every refusal of one that is not.
    public static let reviewFileNameRule = "the name of the review file in the task folder, for example "
        + "pr12_review.json or pr12_review_2.json, with no separator between pr and the number. "
        + "It is a file name, not a path."

    /// The tool arguments for `--post-review NAME`, or what is wrong with the
    /// call. "Invalid arguments" alone left an agent that had written
    /// `pr_12_review.json` guessing at options until it gave up on the review.
    public static func arguments(
        fromCLI words: [String]
    ) -> Result<[String: String], GitHubChangeHostControlOperations.InvalidArguments> {
        guard words.count == 2, words[0] == postReviewOption, isReviewFileName(words[1]) else {
            let given = words.count == 2 ? " '\(words[1])' is not one." : ""
            return .failure(.init(message: "github \(postReviewOption) takes one argument: \(reviewFileNameRule)\(given)"))
        }
        return .success(["operation": postReview, reviewFileKey: words[1]])
    }
}

/// Reads the review file a request names and asks ASTRA to post it. Reaches no
/// network: ASTRA posts it, or tells the agent the user will. Also the door for
/// the tool's other typed requests: a change operation is handed to
/// `GitHubChangePolicy` below, which lives in this file so the rule that this
/// seam cannot send anything covers both.
///
/// The file is read here so the request carries the digest of the bytes the
/// agent asked about. ASTRA posts the file only while it still holds them, which
/// binds what is eligible to this request's artifact and its content — never to
/// whichever review file a run happened to write or touch.
enum GitHubReviewPostPolicy {
    /// The app refuses a larger review file, so reading past it here would only
    /// move the refusal.
    static let reviewFileByteLimit = 256 * 1024

    /// The `github` tool's schema: the gh command route, plus the typed
    /// request. Either `arguments` or `operation`, never both — `handle`
    /// refuses a mix — so `arguments` is no longer required.
    static func githubSchema(base: [String: Any]) -> [String: Any] {
        var schema = base
        guard var input = schema["inputSchema"] as? [String: Any],
              var properties = input["properties"] as? [String: Any] else { return schema }
        properties["operation"] = [
            "type": "string",
            "enum": [GitHubReviewHostControlOperations.postReview] + GitHubChangeHostControlOperations.operations,
            "description": "post_review: ask ASTRA to post the review file named by review_file. "
                + "post_comment, reply_to_thread, resolve_thread, edit_pull_request: ask ASTRA to make that one change "
                + "the user asked for, on the pull request or issue named by repository and number. "
                + "Omit for a gh command. timeout_seconds is accepted but does not apply: ASTRA bounds the call itself."
        ]
        properties[GitHubReviewHostControlOperations.reviewFileKey] = [
            "type": "string",
            "description": "For post_review: the review file's name in the task folder, for example pr12_review.json. "
                + "A file name, not a path."
        ]
        properties[GitHubChangeHostControlOperations.repositoryKey] = [
            "type": "string",
            "description": "For a change: OWNER/REPO on github.com."
        ]
        properties[GitHubChangeHostControlOperations.numberKey] = [
            "type": "integer",
            "description": "For a change: the pull request's number; for post_comment, a pull request's or an issue's."
        ]
        properties[GitHubChangeHostControlOperations.threadKey] = [
            "type": "string",
            "description": "For reply_to_thread and resolve_thread: the review thread's id from pr review-threads."
        ]
        properties[GitHubChangeHostControlOperations.textFileKey] = [
            "type": "string",
            "description": "For post_comment and reply_to_thread: the .md or .txt file in the task folder holding the text. "
                + "For edit_pull_request: the file holding the new description. A file name, not a path."
        ]
        properties[GitHubChangeHostControlOperations.titleFileKey] = [
            "type": "string",
            "description": "For edit_pull_request: the .md or .txt file in the task folder holding the new title on one line. "
                + "A file name, not a path."
        ]
        properties[GitHubChangeHostControlOperations.textDigestKey] = [
            "type": "string",
            "description": "Optional, for a change: the SHA-256 of text_file as hex. The change is refused when the file "
                + "holds other bytes. ASTRA fills it in when it names a change to the user; you can leave it out."
        ]
        properties[GitHubChangeHostControlOperations.titleDigestKey] = [
            "type": "string",
            "description": "Optional, for edit_pull_request: the SHA-256 of title_file as hex, checked the same way."
        ]
        input["properties"] = properties
        input.removeValue(forKey: "required")
        schema["inputSchema"] = input
        return schema
    }

    static func handle(
        arguments: [String: Any],
        configuration: HostControlToolConfiguration,
        requester: (any BrokeredExternalActionRequesting)?,
        diagnostics: HostControlToolDiagnosticsRecorder?
    ) -> MCPServerReply {
        if GitHubChangeHostControlOperations.isChangeOperation(arguments["operation"]) {
            return GitHubChangePolicy.handle(
                arguments: arguments,
                configuration: configuration,
                requester: requester,
                diagnostics: diagnostics
            )
        }
        let fileKey = GitHubReviewHostControlOperations.reviewFileKey
        // `timeout_seconds` is in the tool's schema for its gh commands, and a
        // client that sends it on every call must still be able to ask. It
        // does not apply here: ASTRA bounds the post, and a shorter wait
        // could only turn an answer into "not known yet".
        let unknown = Set(arguments.keys).subtracting(["operation", fileKey, "timeout_seconds"]).sorted()
        guard unknown.isEmpty else {
            return .error(
                code: -32602,
                message: "github post_review takes only operation, \(fileKey) and timeout_seconds; "
                    + "\(unknown.joined(separator: ", ")) belong to a gh command, which is a separate call"
            )
        }
        guard (arguments["operation"] as? String)?.lowercased() == GitHubReviewHostControlOperations.postReview else {
            return .error(
                code: -32602,
                message: "github operation must be \(GitHubReviewHostControlOperations.postReview) or one of "
                    + "\(GitHubChangeHostControlOperations.operations.joined(separator: ", ")); "
                    + "for a gh command pass arguments instead"
            )
        }
        guard let name = arguments[fileKey] as? String,
              GitHubReviewHostControlOperations.isReviewFileName(name) else {
            return .error(
                code: -32602,
                message: "github post_review needs \(fileKey): \(GitHubReviewHostControlOperations.reviewFileNameRule)"
            )
        }
        guard !configuration.taskFolder.isEmpty else {
            return .error(
                code: -32602,
                message: "No task folder is projected, so \(name) cannot be read where ASTRA would find it"
            )
        }
        let data: Data
        do {
            data = try TaskFolderContainment.readRegularFile(
                named: name,
                beneath: TaskFolderContainment.resolvedRoot(configuration.taskFolder),
                byteLimit: reviewFileByteLimit,
                refusal: "read a review file",
                makeError: { GitHubReviewPostError($0) }
            )
        } catch {
            return .error(code: -32602, message: error.localizedDescription)
        }
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let outcome = requester?.postGitHubReview(
            GitHubReviewPostRequest(fileName: name, contentDigest: digest)
        ) ?? .awaitingReview
        diagnostics?.record(
            toolName: "github",
            summary: "github post_review \(name) \(digest) \(outcome.diagnosticWord)",
            result: nil
        )
        return reply(outcome, fileName: name, digest: digest)
    }

    private static func reply(
        _ outcome: BrokeredExternalActionOutcome,
        fileName: String,
        digest: String
    ) -> MCPServerReply {
        var lines = ["review_file: \(fileName)", "content_digest: \(digest)"]
        let isError: Bool
        switch outcome {
        case .awaitingReview:
            isError = false
            lines.append("posted: false")
            lines.append("""
                note: nothing was posted. ASTRA will show this exact review to the user, who decides \
                whether to post it with Post review. Report it as waiting for their review. Do not ask \
                again and do not post it another way.
                """)
        case .performed(let receipt):
            isError = false
            lines.append("posted: true")
            if let url = receipt.url { lines.append("review_url: \(url)") }
            lines.append("""
                note: ASTRA posted this exact file to GitHub when you asked, because this task's \
                permission level (Auto) does not ask first, and recorded it in the chat. Report the \
                link. Do not ask again: this file is posted, and a new review needs a new file name.
                """)
        case .refused(let message):
            isError = true
            lines.append("posted: false")
            lines.append("error: \(message)")
            lines.append("""
                note: nothing was posted. If the error names something you can fix, write the \
                corrected review to a new file name (for example pr12_review_2.json) and ask again; \
                otherwise report the error. Do not post it another way.
                """)
        case .uncertain(let message):
            isError = true
            lines.append("posted: unknown")
            lines.append("error: \(message)")
            lines.append("""
                note: ASTRA may have posted this review and will not post this file again. Do not ask \
                again: check the pull request's reviews with the github tool and report what you find.
                """)
        }
        return .result([
            "content": [["type": "text", "text": lines.joined(separator: "\n")]],
            "isError": isError
        ])
    }
}

/// The names the GitHub change requests answer to, and the one rule for what a
/// well-formed one is. Read by the broker, the `astra-host-control` parser, the
/// app's shell policy for CLI-relay runtimes, the runtime guard's input keys,
/// and the app's own approval record, so the five cannot disagree about which
/// change a call names.
public enum GitHubChangeHostControlOperations {
    public static let repositoryKey = "repository"
    public static let numberKey = "number"
    public static let threadKey = "thread_id"
    public static let textFileKey = "text_file"
    public static let titleFileKey = "title_file"
    /// The SHA-256 a named file must hold, as hex. A call may leave it out; the
    /// command ASTRA shows the user carries it, so that command names one
    /// exact change and still runs as written.
    public static let textDigestKey = "text_sha256"
    public static let titleDigestKey = "title_sha256"
    /// What a change may carry beside `operation` and `timeout_seconds`.
    public static let inputKeys = [
        repositoryKey, numberKey, threadKey, textFileKey, titleFileKey, textDigestKey, titleDigestKey
    ]
    /// The CLI relay's spelling: `astra-host-control github --operation post-comment …`.
    public static let operationOption = "--operation"

    public static var operations: [String] { GitHubChangeRequest.Change.allCases.map(\.rawValue) }

    private static let optionKeys: [(option: String, key: String)] = [
        ("--repository", repositoryKey), ("--number", numberKey), ("--thread-id", threadKey),
        ("--text-file", textFileKey), ("--title-file", titleFileKey),
        ("--text-sha256", textDigestKey), ("--title-sha256", titleDigestKey)
    ]

    public static func isChangeOperation(_ value: Any?) -> Bool {
        (value as? String).flatMap { GitHubChangeRequest.Change(rawValue: $0.lowercased()) } != nil
    }

    /// A text file's name: a bare `.md` or `.txt` name directly under the task
    /// folder, so there is no separator for a traversal to hide in.
    public static func isTextFileName(_ name: String) -> Bool {
        name.range(
            of: #"^[A-Za-z0-9][A-Za-z0-9._-]{0,120}\.(md|txt)$"#,
            options: [.regularExpression, .caseInsensitive]
        ) != nil
    }

    /// `OWNER/REPO`, with no host: these changes go to github.com only.
    public static func isRepository(_ value: String) -> Bool {
        value.range(of: #"^[A-Za-z0-9][A-Za-z0-9-]{0,38}/[A-Za-z0-9._-]{1,100}$"#, options: .regularExpression) != nil
            && !value.hasSuffix("/.") && !value.hasSuffix("/..")
    }

    /// A SHA-256 as this tool writes one: 64 lowercase hex digits.
    public static func isDigest(_ value: String) -> Bool {
        value.range(of: #"^[0-9a-f]{64}$"#, options: .regularExpression) != nil
    }

    /// A review thread's node id as `pr review-threads` prints it.
    public static func isThreadID(_ value: String) -> Bool {
        value.range(of: #"^[A-Za-z0-9_=+/-]{4,200}$"#, options: .regularExpression) != nil
    }

    /// A change as a call names it: everything but the bytes of its files.
    public struct Target: Equatable, Sendable {
        public let change: GitHubChangeRequest.Change
        public let repository: String
        public let number: Int
        public let threadID: String?
        public let textFileName: String?
        public let titleFileName: String?
        /// The digests the call says its files hold, when it says.
        public let expectedTextDigest: String?
        public let expectedTitleDigest: String?
    }

    public struct InvalidArguments: Error, Equatable {
        public let message: String
    }

    /// The change `arguments` name, or what is wrong with them. One change per
    /// call, with exactly the fields that change takes: a field that does not
    /// apply is refused rather than ignored, so a call cannot read as one
    /// change and be performed as another.
    public static func target(from arguments: [String: Any]) -> Result<Target, InvalidArguments> {
        func invalid(_ message: String) -> Result<Target, InvalidArguments> { .failure(InvalidArguments(message: message)) }
        let unknown = Set(arguments.keys).subtracting(inputKeys + ["operation", "timeout_seconds"]).sorted()
        guard unknown.isEmpty else {
            return invalid("a github change takes only operation, \(inputKeys.joined(separator: ", ")) and timeout_seconds; "
                + "\(unknown.joined(separator: ", ")) belong to a gh command, which is a separate call")
        }
        guard let change = (arguments["operation"] as? String)
            .flatMap({ GitHubChangeRequest.Change(rawValue: $0.lowercased()) }) else {
            return invalid("github operation must be one of \(operations.joined(separator: ", "))")
        }
        let name = change.rawValue
        guard let repository = arguments[repositoryKey] as? String, isRepository(repository) else {
            return invalid("github \(name) needs \(repositoryKey): OWNER/REPO on github.com, for example octo-org/octo-repo")
        }
        guard let number = positiveInteger(arguments[numberKey]) else {
            return invalid("github \(name) needs \(numberKey): the pull request's number"
                + (change == .comment ? ", or the issue's" : ""))
        }
        let threadID = arguments[threadKey] as? String
        let textFile = arguments[textFileKey] as? String
        let titleFile = arguments[titleFileKey] as? String
        let textDigest = arguments[textDigestKey] as? String
        let titleDigest = arguments[titleDigestKey] as? String
        for key in [threadKey, textFileKey, titleFileKey, textDigestKey, titleDigestKey] {
            if let value = arguments[key], !(value is String) {
                return invalid("github \(name): \(key) must be a string")
            }
        }
        let takesThread = change == .threadReply || change == .threadResolution
        if takesThread {
            guard let threadID, isThreadID(threadID) else {
                return invalid("github \(name) needs \(threadKey): the thread's id from pr review-threads")
            }
        } else if threadID != nil {
            return invalid("github \(name) does not take \(threadKey)")
        }
        if change == .threadResolution, textFile != nil {
            return invalid("github \(name) does not take \(textFileKey); reply first with reply_to_thread")
        }
        if change != .pullRequestEdit, titleFile != nil {
            return invalid("github \(name) does not take \(titleFileKey)")
        }
        if change == .comment || change == .threadReply, textFile == nil {
            return invalid("github \(name) needs \(textFileKey): the .md or .txt file in the task folder holding the text")
        }
        if change == .pullRequestEdit, textFile == nil, titleFile == nil {
            return invalid("github \(name) needs \(titleFileKey), \(textFileKey), or both")
        }
        for (key, file) in [(textFileKey, textFile), (titleFileKey, titleFile)] {
            if let file, !isTextFileName(file) {
                return invalid("github \(name): \(key) must be the name of a .md or .txt file in the task folder, "
                    + "for example pr12_comment.md. It is a file name, not a path.")
            }
        }
        for (key, digest, fileKey, file) in [(textDigestKey, textDigest, textFileKey, textFile),
                                             (titleDigestKey, titleDigest, titleFileKey, titleFile)] {
            guard let digest else { continue }
            guard file != nil else { return invalid("github \(name): \(key) needs \(fileKey), the file it describes") }
            guard isDigest(digest) else {
                return invalid("github \(name): \(key) must be the file's SHA-256 as 64 lowercase hex digits, or left out")
            }
        }
        return .success(Target(
            change: change, repository: repository, number: number,
            threadID: threadID, textFileName: textFile, titleFileName: titleFile,
            expectedTextDigest: textDigest, expectedTitleDigest: titleDigest
        ))
    }

    /// The tool arguments a CLI relay call spells after `github`, or nil when
    /// its words are not exactly one well-formed change. The binary's parser
    /// and the app's shell policy both call this, so neither accepts a shape
    /// the other refuses.
    public static func arguments(fromCLI words: [String]) -> [String: Any]? {
        guard !words.isEmpty, words.count.isMultiple(of: 2) else { return nil }
        var arguments: [String: Any] = [:]
        var index = 0
        while index < words.count {
            let option = words[index]
            let value = words[index + 1]
            guard let key = option == operationOption ? "operation" : optionKeys.first(where: { $0.option == option })?.key,
                  arguments[key] == nil,
                  !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return nil
            }
            arguments[key] = key == "operation" ? value.replacingOccurrences(of: "-", with: "_").lowercased() : value
            index += 2
        }
        if let raw = arguments[numberKey] as? String {
            guard let number = positiveInteger(raw) else { return nil }
            arguments[numberKey] = number
        }
        guard case .success = target(from: arguments) else { return nil }
        return arguments
    }

    /// The relay command that names this change and the bytes of its files, in
    /// one spelling: what the app shows and records when it asks the user to
    /// allow the change, and a command a CLI-relay runtime can run as written.
    /// Two requests share it only when they would change the same thing to the
    /// same text; the repository is lower-cased, because GitHub reads
    /// `Octo/Repo` and `octo/repo` as one. Every word is one `target(from:)`
    /// accepted, so none needs quoting.
    public static func relayCommand(for request: GitHubChangeRequest) -> String {
        var words = [
            "astra-host-control", "github",
            operationOption, request.change.rawValue.replacingOccurrences(of: "_", with: "-"),
            "--repository", request.repository.lowercased(),
            "--number", String(request.number)
        ]
        if let threadID = request.threadID { words += ["--thread-id", threadID] }
        if let text = request.text { words += ["--text-file", text.fileName, "--text-sha256", text.contentDigest] }
        if let title = request.title { words += ["--title-file", title.fileName, "--title-sha256", title.contentDigest] }
        return words.joined(separator: " ")
    }

    /// Joins the commands of several changes into the one the user is asked
    /// about, and splits it again.
    public static let commandSeparator = " && "

    /// The changes a command names, or nil when any part of it is not exactly
    /// one well-formed change with the digests of its files.
    public static func targets(inCommand command: String) -> [Target]? {
        let parts = command.components(separatedBy: commandSeparator)
        var targets: [Target] = []
        for part in parts {
            let words = part.split(separator: " ", omittingEmptySubsequences: false).map(String.init)
            guard words.count > 2, words[0] == "astra-host-control", words[1] == "github",
                  words[2] == operationOption,
                  let arguments = arguments(fromCLI: Array(words.dropFirst(2))),
                  case .success(let target) = target(from: arguments),
                  (target.textFileName == nil) == (target.expectedTextDigest == nil),
                  (target.titleFileName == nil) == (target.expectedTitleDigest == nil) else {
                return nil
            }
            targets.append(target)
        }
        return targets.isEmpty ? nil : targets
    }

    private static func positiveInteger(_ value: Any?) -> Int? {
        let number: Int?
        switch value {
        case let text as String:
            number = text.count <= 10 && !text.isEmpty && text.allSatisfy({ $0.isASCII && $0.isNumber }) ? Int(text) : nil
        case let boxed as NSNumber where CFGetTypeID(boxed) != CFBooleanGetTypeID():
            number = boxed.doubleValue == boxed.doubleValue.rounded() ? Int(exactly: boxed.doubleValue) : nil
        default:
            number = nil
        }
        return number.flatMap { (1...Int(Int32.max)).contains($0) ? $0 : nil }
    }
}

/// Reads the text a change request names and asks ASTRA to make the change.
/// Reaches no network: ASTRA makes it, or asks the user first.
///
/// The files are read here so the request carries the digest of the bytes the
/// agent asked about, as a review request does (`GitHubReviewPostPolicy`).
enum GitHubChangePolicy {
    /// GitHub refuses a comment or description past 65,536 characters, and the
    /// app refuses a larger file, so reading past it would only move the refusal.
    static let textFileByteLimit = 256 * 1024
    static let titleFileByteLimit = 1024

    static func handle(
        arguments: [String: Any],
        configuration: HostControlToolConfiguration,
        requester: (any BrokeredExternalActionRequesting)?,
        diagnostics: HostControlToolDiagnosticsRecorder?
    ) -> MCPServerReply {
        let target: GitHubChangeHostControlOperations.Target
        switch GitHubChangeHostControlOperations.target(from: arguments) {
        case .success(let named): target = named
        case .failure(let error): return .error(code: -32602, message: error.message)
        }
        guard !configuration.taskFolder.isEmpty else {
            return .error(
                code: -32602,
                message: "No task folder is projected, so the files a GitHub change names cannot be read where ASTRA would find them"
            )
        }
        let root = TaskFolderContainment.resolvedRoot(configuration.taskFolder)
        func named(_ name: String?, expecting expected: String?, limit: Int) throws -> GitHubChangeRequest.NamedText? {
            guard let name else { return nil }
            let data = try TaskFolderContainment.readRegularFile(
                named: name,
                beneath: root,
                byteLimit: limit,
                refusal: "read a text file",
                makeError: { GitHubReviewPostError($0) }
            )
            let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            if let expected, expected != digest {
                throw GitHubReviewPostError(
                    "\(name) no longer holds the text this call names, so nothing was changed on GitHub. "
                        + "Ask again without the sha256 to have ASTRA read the file as it is now."
                )
            }
            return GitHubChangeRequest.NamedText(fileName: name, contentDigest: digest)
        }
        let request: GitHubChangeRequest
        do {
            request = GitHubChangeRequest(
                change: target.change,
                repository: target.repository,
                number: target.number,
                threadID: target.threadID,
                text: try named(target.textFileName, expecting: target.expectedTextDigest, limit: textFileByteLimit),
                title: try named(target.titleFileName, expecting: target.expectedTitleDigest, limit: titleFileByteLimit)
            )
        } catch {
            return .error(code: -32602, message: error.localizedDescription)
        }
        // With no app to take the request nothing records it, so nobody
        // would be asked: that is a refusal, not a wait for the user.
        let outcome = requester?.makeGitHubChange(request) ?? .refused(
            message: "ASTRA is not attached to this run, so it can neither make this change nor ask the user about it."
        )
        diagnostics?.record(
            toolName: "github",
            summary: "github \(request.change.rawValue) \(request.repository)#\(request.number) \(outcome.diagnosticWord)",
            result: nil
        )
        return reply(outcome, request: request)
    }

    private static func reply(_ outcome: BrokeredExternalActionOutcome, request: GitHubChangeRequest) -> MCPServerReply {
        var lines = [
            "operation: \(request.change.rawValue)",
            "repository: \(request.repository)",
            "number: \(request.number)"
        ]
        if let threadID = request.threadID { lines.append("thread_id: \(threadID)") }
        if let text = request.text { lines.append("text_file: \(text.fileName)") }
        if let title = request.title { lines.append("title_file: \(title.fileName)") }
        let isError: Bool
        switch outcome {
        case .awaitingReview:
            isError = false
            lines.append("changed: false")
            lines.append("""
                note: nothing was changed on GitHub. This task's permission level asks first, so ASTRA \
                asks the user to allow this change when your turn ends. If the user asked for other GitHub \
                changes too, ask for each of them now, so the user is asked once for all of them. Then end \
                your turn and say they are waiting for the user's permission. When the user allows them \
                ASTRA continues this turn: make these same calls again then, without changing the files. \
                Do not make the changes another way.
                """)
        case .performed(let receipt):
            isError = false
            lines.append("changed: true")
            if let url = receipt.url { lines.append("url: \(url)") }
            lines.append("""
                note: ASTRA made this change on GitHub and recorded it in the chat. Report the link. Do \
                not make it again.
                """)
        case .refused(let message):
            isError = true
            lines.append("changed: false")
            lines.append("error: \(message)")
            lines.append("""
                note: nothing was changed on GitHub. If the error names something you can fix, fix it \
                and ask again; otherwise report the error. Do not make the change another way.
                """)
        case .uncertain(let message):
            isError = true
            lines.append("changed: unknown")
            lines.append("error: \(message)")
            lines.append("""
                note: ASTRA may have made this change. Before anything else, read the pull request or \
                issue with the github tool; then do what the error above says, and report what you find.
                """)
        }
        return .result([
            "content": [["type": "text", "text": lines.joined(separator: "\n")]],
            "isError": isError
        ])
    }
}

struct GitHubReviewPostError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

extension BrokeredExternalActionOutcome {
    /// One word for the diagnostics line; never a message, which can quote a
    /// provider's reply.
    var diagnosticWord: String {
        switch self {
        case .awaitingReview: "awaiting_review"
        case .performed: "performed"
        case .refused: "refused"
        case .uncertain: "uncertain"
        }
    }
}
