import CryptoKit
import Foundation

/// How the broker asks ASTRA to act outside the machine for the run it serves.
///
/// The broker never sends anything itself. It stages a connector write, or reads
/// a review or text file the agent names, and asks. ASTRA answers from the run's
/// permission level, which the broker never reads: where that level asks first
/// the answer is `awaitingReview` and the user decides later in a sheet; where
/// it does not, ASTRA sends through the same checks the sheet uses and answers
/// with what happened. The agent gets that answer as its tool result, so it can
/// build on a key the write created, and nothing about the send waits for the
/// run to end (spec decision 15).
///
/// Bound by ASTRA to one task and run when the broker session is prepared, like
/// `TaskHistoryReading`: nothing in a request chooses the task, the run, or the
/// level. A broker with no requester — the standalone helper, or a run ASTRA did
/// not bind — answers every request as `awaitingReview`.
public protocol BrokeredExternalActionRequesting: Sendable {
    /// Asks ASTRA to send a connector write the broker has just staged.
    func sendStagedConnectorMutation(_ request: StagedConnectorMutationRequest) -> BrokeredExternalActionOutcome
    /// Asks ASTRA to post a pull-request review file the agent wrote.
    func postGitHubReview(_ request: GitHubReviewPostRequest) -> BrokeredExternalActionOutcome
    /// Asks ASTRA to make one GitHub change the user asked for: a comment, a
    /// review-thread reply or resolution, or a pull request's title and
    /// description.
    func makeGitHubChange(_ request: GitHubChangeRequest) -> BrokeredExternalActionOutcome
    /// Whether ASTRA would ever open a held-back connector for this run. When it
    /// would not, the broker is given no held-back value to open.
    var mayAllowHeldBackConnectors: Bool { get }
    /// Asks ASTRA to open, for a read, a connector this run was launched without
    /// the credentials for. True only once ASTRA has saved that it allowed it.
    func allowHeldBackConnector(_ withholding: BrokeredConnectorCredentialWithholding) -> Bool
}

public extension BrokeredExternalActionRequesting {
    var mayAllowHeldBackConnectors: Bool { false }
    func allowHeldBackConnector(_: BrokeredConnectorCredentialWithholding) -> Bool { false }
}

public struct StagedConnectorMutationRequest: Equatable, Sendable {
    /// The envelope the broker wrote for this request, never one the agent named.
    public let stagedPath: String
    /// SHA-256 of the bytes the broker wrote. ASTRA sends only those bytes.
    public let requestDigest: String
    /// The base URL of the connector the broker composed this against — the
    /// one the run's launch projected. Auto has no sheet to show where a write
    /// goes, so it sends only while the connector still points there.
    public let connectorBaseURL: String
    /// `ConnectorCredentialFingerprint` of the credential the run's launch
    /// projected for that connector, or empty when none was. Auto sends only
    /// under that same account, never one swapped in after the run started.
    public let credentialFingerprint: String
    /// The `timeout_seconds` the call carried, already bounded by the broker,
    /// or nil for ASTRA's default. The send happens now, so the timeout the
    /// tool advertises is the one it gets.
    public let timeoutSeconds: TimeInterval?

    public init(
        stagedPath: String,
        requestDigest: String,
        connectorBaseURL: String,
        credentialFingerprint: String,
        timeoutSeconds: TimeInterval? = nil
    ) {
        self.stagedPath = stagedPath
        self.requestDigest = requestDigest
        self.connectorBaseURL = connectorBaseURL
        self.credentialFingerprint = credentialFingerprint
        self.timeoutSeconds = timeoutSeconds
    }
}

/// A non-secret name for the account a connector write goes out under: a
/// SHA-256 over the credential, never the credential. The broker computes it
/// from what the run's launch projected and ASTRA from the Keychain right
/// where it builds the header, so Auto can tell they are still the same.
public enum ConnectorCredentialFingerprint {
    /// Jira's: the email and API token its Basic header is built from.
    public static func jira(email: String, token: String) -> String {
        SHA256.hash(data: Data("jira\u{0}\(email)\u{0}\(token)".utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

extension HostControlConnector {
    /// A credential's value as the run's launch projected it into the broker's
    /// environment, or nil when it is missing or blank.
    func projectedCredential(named logicalName: String, environment: [String: String]) -> String? {
        guard let key = environmentKey(forLogicalName: logicalName),
              let value = environment[key],
              !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        return value
    }
}

public struct GitHubReviewPostRequest: Equatable, Sendable {
    /// A bare file name directly under the task folder. ASTRA resolves it
    /// against its own record of the task folder, not against a path the broker
    /// or the agent spelled.
    public let fileName: String
    /// SHA-256 of the bytes the broker read when the agent asked. ASTRA posts the
    /// file only while it still holds exactly these bytes, so what is eligible is
    /// this request's artifact, never whatever review file a run touched.
    public let contentDigest: String

    public init(fileName: String, contentDigest: String) {
        self.fileName = fileName
        self.contentDigest = contentDigest
    }
}

/// One change on github.com the agent asks ASTRA to make for the user.
///
/// The target is spelled out and the text is named, never carried: a comment is
/// prose, and prose does not survive a shell argument or belong in a tool
/// input the run guard reads. ASTRA resolves each name against its own record
/// of the task folder and uses the file only while it still holds the bytes
/// the broker read, so what goes out is what the agent asked about.
public struct GitHubChangeRequest: Equatable, Sendable {
    /// The four changes, by the operation name the tool takes.
    public enum Change: String, Equatable, Sendable, CaseIterable {
        /// A comment on a pull request or an issue.
        case comment = "post_comment"
        /// A reply in a pull-request review thread.
        case threadReply = "reply_to_thread"
        /// Marking a pull-request review thread resolved.
        case threadResolution = "resolve_thread"
        /// A pull request's title, its description, or both.
        case pullRequestEdit = "edit_pull_request"
    }

    /// A file directly under the task folder, and the SHA-256 of the bytes the
    /// broker read from it when the agent asked.
    public struct NamedText: Equatable, Sendable {
        public let fileName: String
        public let contentDigest: String

        public init(fileName: String, contentDigest: String) {
            self.fileName = fileName
            self.contentDigest = contentDigest
        }
    }

    public let change: Change
    /// `OWNER/REPO` on github.com.
    public let repository: String
    /// The pull request's number; for a comment, a pull request's or an issue's.
    public let number: Int
    /// The review thread's node id, for a reply or a resolution.
    public let threadID: String?
    /// The comment, the reply, or the pull request's new description.
    public let text: NamedText?
    /// The pull request's new title.
    public let title: NamedText?

    public init(
        change: Change,
        repository: String,
        number: Int,
        threadID: String? = nil,
        text: NamedText? = nil,
        title: NamedText? = nil
    ) {
        self.change = change
        self.repository = repository
        self.number = number
        self.threadID = threadID
        self.text = text
        self.title = title
    }
}

/// What ASTRA did with a request.
public enum BrokeredExternalActionOutcome: Equatable, Sendable {
    /// This run's level asks first. Nothing was sent; the user reviews it.
    case awaitingReview
    /// Sent, with what the destination answered.
    case performed(BrokeredExternalActionReceipt)
    /// Not sent, and nothing went out.
    case refused(message: String)
    /// It may have happened. ASTRA will not send it again, and the agent must
    /// not ask again: a second request could be a second write.
    case uncertain(message: String)
}

public struct BrokeredExternalActionReceipt: Equatable, Sendable {
    /// What the destination named the result, e.g. `STAR-12558`.
    public let identifier: String?
    /// Where to see it.
    public let url: String?

    public init(identifier: String?, url: String?) {
        self.identifier = identifier
        self.url = url
    }
}
