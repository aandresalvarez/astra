import Darwin
import Foundation
import SwiftData
import ASTRACore
import ASTRAModels
import ASTRAPersistence
import HostControlToolSupport

enum ConnectorMutationCoordinatorError: LocalizedError, Equatable {
    case noTaskFolder
    case staleProposal(String)
    case unreadableStagedPayload(String)
    case unsupportedOperation(serviceType: String, operation: String)
    case routeMismatch(staged: String, expected: String)
    case targetMismatch(target: String, issueKey: String)
    case connectorNotFound(String)
    case connectorServiceMismatch(expected: String, found: String)
    case connectorChangedSinceReview(reviewed: String, now: String)
    /// Auto: the connector points somewhere other than it did when the run
    /// launched, so this run's proposal is not sent there.
    case connectorChangedSinceLaunch(launched: String, now: String)
    /// Auto: the connector's credential is not the one the run launched with.
    case credentialChangedSinceLaunch(alias: String)
    /// The person switched the connection off in the task's workspace.
    /// `byAuto`: the agent was told, so it proposes again.
    case connectorTurnedOff(name: String, workspace: String, byAuto: Bool)
    case missingCredential(String)
    case invalidBaseURL(String)
    case insecureTransport(alias: String, url: String)
    case requestFailed(statusCode: Int, message: String)
    case alreadySent(String)
    case sendNotReserved(reason: String)
    case dispatchedWithoutConfirmation(target: String, reason: String)
    case sentButNotRecorded(target: String, reason: String)
    /// Auto could not durably record the proposal, so it did not send it.
    case proposalNotRecorded(reason: String)
    /// Auto tried this one when the agent proposed it, and the agent was told
    /// why it did not go. Not a send anyone can make from the dock.
    case returnedToAgent(target: String)
    /// Auto: the user stopped the run before its proposal went out.
    case runStopped

    var errorDescription: String? {
        switch self {
        case .noTaskFolder:
            "ASTRA could not resolve this task's folder, so the staged payload cannot be read."
        case let .staleProposal(message):
            message
        case let .unreadableStagedPayload(message):
            "The staged payload could not be read: \(message)"
        case let .unsupportedOperation(serviceType, operation):
            "ASTRA does not know how to perform \(serviceType) \(operation), so it will not send it."
        case let .routeMismatch(staged, expected):
            "The staged request targets \(staged), but ASTRA sends \(operationDescription(expected)) "
                + "for this operation. Refusing to send."
        case let .targetMismatch(target, issueKey):
            "This proposal is labelled \u{201C}\(target)\u{201D}, but its request goes to \(issueKey). "
                + "Refusing to describe it as one thing and send it as another."
        case let .connectorNotFound(id):
            "The connector this proposal was composed against (\(id)) no longer exists."
        case let .connectorServiceMismatch(expected, found):
            "The proposal names a \(expected) connector but that connector is now a \(found) connector."
        case let .connectorChangedSinceReview(reviewed, now):
            "This proposal was reviewed as a request to \(reviewed), but it would now go to \(now). "
                + "Refusing to send; reopen the review to approve the new destination."
        case let .connectorChangedSinceLaunch(launched, now):
            "This run composed the proposal for \(launched), but the connector now sends to \(now). "
                + "ASTRA did not send it; start a new run to use the connector as it is now."
        case let .credentialChangedSinceLaunch(alias):
            "The \(alias) connector's credential changed after this run started, so ASTRA did not send the "
                + "proposal under a different account. Start a new run to use the connector as it is now."
        case let .connectorTurnedOff(name, workspace, byAuto):
            byAuto
                ? "\(name) is turned off in \(workspace), so ASTRA did not send this. If it is still wanted, turn "
                    + "\(name) on there and ask the agent to propose it again."
                : "\(name) is turned off in \(workspace). Turn it on there to send this."
        case let .missingCredential(alias):
            "The \(alias) connector has no usable credential in the Keychain, so ASTRA cannot send this."
        case let .invalidBaseURL(url):
            "The connector's base URL (\(url)) is not a valid http(s) URL."
        case let .insecureTransport(alias, url):
            "The \(alias) connector points at \(url), which would send its credential over "
                + "unprotected HTTP. Refusing to send; set an HTTPS base URL in Connectors."
        case let .requestFailed(statusCode, message):
            statusCode > 0
                ? "The connector rejected the request (HTTP \(statusCode)): \(message)"
                : "The request could not be completed: \(message)"
        case let .alreadySent(target):
            "ASTRA already sent this proposal to \(target). It will not be sent a second time."
        case let .sendNotReserved(reason):
            "ASTRA could not durably record that it was about to send this, so it did not send it "
                + "(\(reason)). Nothing has been sent. Free some disk space or fix permissions on the "
                + "task folder, then try again."
        case let .dispatchedWithoutConfirmation(target, reason):
            "ASTRA sent this to \(target) but never got an answer it could trust (\(reason)). The "
                + "change may or may not have been made — check \(target) before proposing it again. "
                + "ASTRA will not send it a second time."
        case let .sentButNotRecorded(target, reason):
            "ASTRA sent this to \(target) and the connector accepted it, but the receipt could not be "
                + "saved to this task (\(reason)). The change has been made — do not send it again."
        case let .proposalNotRecorded(reason):
            "ASTRA could not record this proposal on the task (\(reason)), so it did not send it."
        case .runStopped:
            "This run was stopped, so ASTRA did not send this proposal."
        case let .returnedToAgent(target):
            "Auto tried to send this to \(target) when the agent proposed it, and the agent was told why it "
                + "did not go. ASTRA will not send it from here; if it is still wanted, ask the agent to propose "
                + "it again."
        }
    }

    private func operationDescription(_ value: String) -> String { value }

    /// The provider status, when there was one. Zero means ASTRA never got a
    /// reply — a refusal before the request, or a transport failure.
    var statusCode: Int {
        if case let .requestFailed(statusCode, _) = self { return statusCode }
        return 0
    }

    /// Whether the write may already have happened, so offering to retry could
    /// duplicate it. The review sheet reads this to decide whether the send
    /// button comes back.
    ///
    /// "May" is doing the work. `dispatchedWithoutConfirmation` is terminal even
    /// though ASTRA does not know that anything was written: a dropped
    /// connection after a `POST` is indistinguishable from a slow success, and
    /// between showing a second Send button and not showing one, only one of
    /// those two mistakes files a duplicate ticket in someone's tracker. The
    /// user is told to go and look, which is the only honest instruction
    /// available.
    var isTerminal: Bool {
        switch self {
        case .alreadySent, .dispatchedWithoutConfirmation, .sentButNotRecorded: true
        default: false
        }
    }
}

/// What ASTRA actually sent, and what came back.
struct ConnectorMutationReceipt: Codable, Sendable, Equatable {
    let version: Int
    /// Which proposal this resolves. The path, not the digest — see
    /// `TaskStagedConnectorMutation.requestDigest` for why identical content is
    /// not the same proposal.
    let stagedPayloadPath: String
    let requestDigest: String
    let serviceType: String
    let operation: String
    let target: String
    /// Where it actually went, resolved from the connector rather than from the
    /// envelope, so the transcript records the host that received the write.
    let destinationURL: String
    let statusCode: Int
    /// Provider-assigned identifier, e.g. `STAR-12558`. Absent when the response
    /// did not name one.
    let createdKey: String?
    let createdURL: String?
    /// Who let ASTRA send it. Absent on receipts written before levels were
    /// harmonized, every one of which the user reviewed in the sheet.
    let authorization: ExternalActionAuthorization?

    init(
        stagedPayloadPath: String,
        requestDigest: String,
        serviceType: String,
        operation: String,
        target: String,
        destinationURL: String,
        statusCode: Int,
        createdKey: String?,
        createdURL: String?,
        authorization: ExternalActionAuthorization? = nil
    ) {
        version = 2
        self.stagedPayloadPath = stagedPayloadPath
        self.requestDigest = requestDigest
        self.serviceType = serviceType
        self.operation = operation
        self.target = target
        self.destinationURL = destinationURL
        self.statusCode = statusCode
        self.createdKey = createdKey
        self.createdURL = createdURL
        self.authorization = authorization
    }
}

/// Records that a send was attempted and did not succeed.
///
/// Not a resolution — `ConnectorMutationRequirementResolver` deliberately
/// ignores this type when deciding what is still pending, so a transient 503
/// leaves the proposal reviewable and re-sendable instead of silently
/// disappearing.
struct ConnectorMutationFailure: Codable, Sendable, Equatable {
    let version: Int
    let stagedPayloadPath: String
    let requestDigest: String
    let statusCode: Int
    let message: String

    init(stagedPayloadPath: String, requestDigest: String, statusCode: Int, message: String) {
        version = 2
        self.stagedPayloadPath = stagedPayloadPath
        self.requestDigest = requestDigest
        self.statusCode = statusCode
        self.message = message
    }
}

/// The record that ASTRA dispatched a write and never learned the outcome.
///
/// Deliberately not a `ConnectorMutationFailure` with a different event type.
/// The two say opposite things to whoever reads the transcript next — a failure
/// means the tracker is unchanged, this means it might not be — and the
/// resolver retires them differently. Sharing a payload would have made that
/// difference a string comparison on the event type, which is exactly how the
/// distinction gets lost.
struct ConnectorMutationIndeterminateOutcome: Codable, Sendable, Equatable {
    let version: Int
    let stagedPayloadPath: String
    let requestDigest: String
    let serviceType: String
    let operation: String
    let target: String
    /// The host that received the dispatch, so the person checking knows where
    /// to look.
    let destinationURL: String
    /// The provider status, when one arrived. Zero means the reply never did.
    let statusCode: Int
    let message: String

    init(
        stagedPayloadPath: String,
        requestDigest: String,
        serviceType: String,
        operation: String,
        target: String,
        destinationURL: String,
        statusCode: Int,
        message: String
    ) {
        version = 1
        self.stagedPayloadPath = stagedPayloadPath
        self.requestDigest = requestDigest
        self.serviceType = serviceType
        self.operation = operation
        self.target = target
        self.destinationURL = destinationURL
        self.statusCode = statusCode
        self.message = message
    }
}

struct ConnectorMutationReviewField: Equatable, Identifiable {
    let id: String
    let label: String
    let value: String
    let isMonospaced: Bool
}

/// A staged mutation, read back and rendered for review.
///
/// Carries the pretty-printed request body verbatim as well as a field list.
/// The field list is the readable version and the body is the authority — an
/// approval that only ever showed a summary would be an approval of the
/// summary, and the summary is not what gets sent.
struct ConnectorMutationProposal: Equatable, Identifiable {
    let serviceType: String
    let operation: String
    let connectorID: String
    /// The resolved connector's own name, read from the `Connector` row that
    /// `connectorID` names — never the envelope's `connector_alias`.
    ///
    /// The envelope is agent-writable and only its `connector_id` decides where
    /// the credential goes. An alias copied straight out of it could therefore
    /// name a sandbox while the write went to production, and the user would
    /// have approved a sentence that was never true.
    let connectorAlias: String
    /// What the envelope claimed to be proposing against, kept so a discrepancy
    /// can be shown rather than silently corrected.
    let proposedConnectorAlias: String
    /// The absolute URL ASTRA would POST to, resolved from the connector's base
    /// URL. The one field that says which host receives the credential.
    let destinationURL: String
    let target: String
    let summary: String
    let requestMethod: String
    let requestPath: String
    let stagedPayloadPath: String
    let requestDigest: String
    let byteCount: Int
    /// Canonical bytes, exactly as staged. What gets sent.
    let requestBody: Data
    /// The same bytes, re-indented. What gets shown.
    let requestBodyText: String

    var id: String { stagedPayloadPath }

    /// Non-empty when what the agent said and what ASTRA resolved disagree.
    /// Surfaced, not suppressed: the disagreement is the interesting part.
    var warnings: [String] {
        guard proposedConnectorAlias.caseInsensitiveCompare(connectorAlias) != .orderedSame else {
            return []
        }
        return [
            "The agent labelled this proposal “\(proposedConnectorAlias)”, but the connector it names "
                + "is “\(connectorAlias)”. ASTRA will use “\(connectorAlias)” and send to the address below."
        ]
    }

    var fields: [ConnectorMutationReviewField] {
        [
            ConnectorMutationReviewField(id: "connector", label: "Connector", value: "\(connectorAlias) (\(serviceType))", isMonospaced: false),
            ConnectorMutationReviewField(id: "operation", label: "ASTRA will perform", value: operation, isMonospaced: true),
            ConnectorMutationReviewField(id: "endpoint", label: "ASTRA will send to", value: "\(requestMethod) \(destinationURL)", isMonospaced: true),
            ConnectorMutationReviewField(id: "target", label: "Destination", value: target, isMonospaced: false),
            ConnectorMutationReviewField(id: "summary", label: "Summary", value: summary, isMonospaced: false)
        ]
        // Read out of the bytes that will be sent, not out of anything the
        // envelope says about them.
        + ConnectorMutationReviewContent.fields(operation: operation, requestBody: requestBody)
        + [
            ConnectorMutationReviewField(id: "staged-path", label: "Staged file", value: stagedPayloadPath, isMonospaced: true),
            ConnectorMutationReviewField(id: "digest", label: "Payload digest", value: requestDigest, isMonospaced: true)
        ]
    }
}

/// Owns the app's side of a staged connector mutation: reading it back for
/// review, sending it, and recording what happened.
///
/// The agent proposed; this is where it is disposed of — by the user in the
/// review sheet, or, where the run's level does not ask, by Auto at the moment
/// the broker asks (`sendWhenProposed`). Both go through `prepare` and `send`.
@MainActor
final class ConnectorMutationCoordinator {
    typealias DurableEventSave = @MainActor (
        _ workspace: Workspace?,
        _ modelContext: ModelContext,
        _ taskID: UUID,
        _ auditFields: [String: String]
    ) throws -> Void

    private let modelContext: ModelContext
    private let sender: any ConnectorMutationSending
    private let secretStore: SecretStore
    private let durableEventSave: DurableEventSave

    init(
        modelContext: ModelContext,
        sender: any ConnectorMutationSending = URLSessionConnectorMutationSender(),
        secretStore: SecretStore = SecretStoreSeam.required,
        durableEventSave: @escaping DurableEventSave = { workspace, modelContext, taskID, auditFields in
            try WorkspacePersistenceCoordinator.saveAndAutoExportOrThrow(
                workspace: workspace,
                modelContext: modelContext,
                taskID: taskID,
                auditFields: auditFields
            )
        }
    ) {
        self.modelContext = modelContext
        self.sender = sender
        self.secretStore = secretStore
        self.durableEventSave = durableEventSave
    }

    /// Re-reads the staged payload, refuses if it is not byte-identical to what
    /// was recorded, and resolves the connector it names.
    ///
    /// Verified at review time as well as at send time, and for a different
    /// reason. Verifying at send stops a payload swapped after approval;
    /// verifying here stops the user approving bytes that already changed. Both
    /// have to hold, or "the user read it" stops meaning anything.
    func prepare(
        task: AgentTask,
        pending: TaskStagedConnectorMutation
    ) throws -> ConnectorMutationProposal {
        let staged = try readStaged(
            task: task,
            path: pending.stagedPayloadPath,
            digest: pending.requestDigest
        )
        // Refused before it is ever shown. A proposal whose write already went
        // out has nothing left to approve, and re-rendering it as pending is
        // how a second identical POST gets a plausible-looking click.
        guard !Self.hasBeenSent(stagedPath: staged.path) else {
            throw ConnectorMutationCoordinatorError.alreadySent(staged.target)
        }
        guard !Self.wasReturnedToAgent(stagedPath: staged.path) else {
            throw ConnectorMutationCoordinatorError.returnedToAgent(target: staged.target)
        }
        return try resolveProposal(staged, task: task, byAuto: pending.authorization == .autoPolicy)
    }

    private func readStaged(
        task: AgentTask,
        path: String,
        digest: String
    ) throws -> ConnectorMutationStaging.StagedConnectorMutation {
        let taskFolder = TaskWorkspaceAccess(task: task).taskFolder
        guard !taskFolder.isEmpty else {
            throw ConnectorMutationCoordinatorError.noTaskFolder
        }
        do {
            return try ConnectorMutationStaging.read(
                atPath: path,
                containedIn: taskFolder,
                expectedDigest: digest
            )
        } catch let error as ConnectorMutationStagingError {
            throw ConnectorMutationCoordinatorError.staleProposal(error.message)
        } catch {
            throw ConnectorMutationCoordinatorError.unreadableStagedPayload(error.localizedDescription)
        }
    }

    /// Turns a staged envelope into the thing the user is asked to approve, by
    /// resolving every claim in it that ASTRA does not have to take on trust.
    ///
    /// The route, the connector, and the destination URL are all derived here
    /// rather than at send time, so the sheet shows what will actually happen
    /// and a proposal ASTRA would refuse is refused before it is displayed —
    /// not after the user has approved it.
    private func resolveProposal(
        _ staged: ConnectorMutationStaging.StagedConnectorMutation,
        task: AgentTask,
        byAuto: Bool
    ) throws -> ConnectorMutationProposal {
        guard let definition = ConnectorMutationOperations.definition(
            serviceType: staged.serviceType,
            operation: staged.operation
        ) else {
            throw ConnectorMutationCoordinatorError.unsupportedOperation(
                serviceType: staged.serviceType,
                operation: staged.operation
            )
        }
        // The envelope declared a route; this is where it has to agree with the
        // one ASTRA derived. A rewritten path cannot redirect the credential.
        //
        // The path that is used from here on is `path` — rebuilt from ASTRA's
        // template, with at most one segment (a ticket key, validated) taken
        // from the envelope. The envelope's own string is only ever an argument
        // to that derivation.
        let stagedRoute = "\(staged.requestMethod.uppercased()) \(staged.requestPath)"
        let expectedRoute = "\(definition.method) \(definition.pathTemplate)"
        guard staged.requestMethod.uppercased() == definition.method,
              let path = definition.resolvedPath(forStagedPath: staged.requestPath) else {
            throw ConnectorMutationCoordinatorError.routeMismatch(staged: stagedRoute, expected: expectedRoute)
        }
        guard definition.target(staged.target, namesTheTicketIn: path) else {
            throw ConnectorMutationCoordinatorError.targetMismatch(
                target: staged.target,
                issueKey: definition.issueKey(inResolvedPath: path) ?? path
            )
        }

        let connector = try resolveConnector(staged)
        // Staged while the connection was on. Off in this workspace since, it
        // gives no access here, and an approval does not turn it on again.
        // At review and at send: the sheet may have been open meanwhile.
        if let workspace = task.workspace, ConnectionSwitch.switchedOffAccountIDs(in: workspace).contains(connector.id) {
            throw ConnectorMutationCoordinatorError.connectorTurnedOff(
                name: connector.name, workspace: workspace.name, byAuto: byAuto
            )
        }
        guard let url = Self.url(baseURL: connector.baseURL, path: path) else {
            throw ConnectorMutationCoordinatorError.invalidBaseURL(connector.baseURL)
        }
        try Self.requireProtectedTransport(connector)
        return ConnectorMutationProposal(
            serviceType: staged.serviceType,
            operation: staged.operation,
            connectorID: staged.connectorID,
            connectorAlias: connector.name,
            proposedConnectorAlias: staged.connectorAlias,
            destinationURL: url.absoluteString,
            target: staged.target,
            summary: staged.summary,
            requestMethod: definition.method,
            requestPath: path,
            stagedPayloadPath: staged.path,
            requestDigest: staged.digest,
            byteCount: staged.byteCount,
            requestBody: staged.requestBody,
            requestBodyText: Self.readableJSON(staged.requestBody)
        )
    }

    /// Performs the mutation the user approved, using the connector credential
    /// the agent never held.
    ///
    /// Re-reads and re-verifies rather than sending `proposal`'s in-memory copy.
    /// The sheet may have been open for minutes and the staging directory is
    /// agent-writable, so the bytes that go out have to be proven to be the
    /// bytes that were read — anything else makes the review advisory.
    @discardableResult
    /// `authorization` says who let ASTRA send it: the user in the review sheet,
    /// or Auto without asking. It is recorded on the receipt and changes nothing
    /// about the checks below, which hold the same for both.
    /// `timeoutSeconds` bounds the exchange; nil is the sender's default.
    func send(
        task: AgentTask,
        proposal: ConnectorMutationProposal,
        authorization: ExternalActionAuthorization = .userReviewed,
        launchCredential: String? = nil,
        timeoutSeconds: TimeInterval? = nil
    ) async throws -> ConnectorMutationReceipt {
        guard !Self.hasBeenSent(stagedPath: proposal.stagedPayloadPath) else {
            throw ConnectorMutationCoordinatorError.alreadySent(proposal.target)
        }
        guard !Self.wasReturnedToAgent(stagedPath: proposal.stagedPayloadPath) else {
            throw ConnectorMutationCoordinatorError.returnedToAgent(target: proposal.target)
        }
        let staged = try readStaged(
            task: task,
            path: proposal.stagedPayloadPath,
            digest: proposal.requestDigest
        )

        // Three phases, and the boundaries between them are the whole design.
        //
        //   1. Refuse, freely. Nothing is reserved and nothing has been sent, so
        //      any error here leaves the proposal exactly as reviewable as it
        //      was.
        //   2. Reserve, durably. After this line ASTRA has promised not to send
        //      this proposal twice, and that promise survives a crash.
        //   3. Dispatch. After this line the provider may have committed the
        //      write, so no outcome may re-enable the send button.
        //
        // The reservation used to sit *after* the response, best-effort. That
        // ordering could only ever lose: the case the marker exists for is the
        // one where the durable record failed, and a `try?` write in the same
        // unwritable folder fails the same way. Reserving first means the worst
        // case is a proposal that was never sent, instead of a write that
        // happened and left no trace.
        let request: ConnectorMutationHTTPRequest
        let current: ConnectorMutationProposal
        do {
            current = try resolveProposal(staged, task: task, byAuto: authorization == .autoPolicy)
            // The connector is resolved twice — once for the sheet, once here —
            // so the approval covers a destination and not just a payload. A
            // connector edited, re-pointed, or swapped while the sheet was open
            // makes this a different request than the one that was read.
            guard current.destinationURL == proposal.destinationURL,
                  current.connectorID == proposal.connectorID else {
                throw ConnectorMutationCoordinatorError.connectorChangedSinceReview(
                    reviewed: "\(proposal.connectorAlias) (\(proposal.destinationURL))",
                    now: "\(current.connectorAlias) (\(current.destinationURL))"
                )
            }
            request = try buildRequest(current, timeoutSeconds: timeoutSeconds, launchCredential: launchCredential)
            try Self.reserveSend(stagedPath: staged.path, target: proposal.target)
        } catch {
            // Recorded, then rethrown. The sheet shows the error and the row
            // stays pending; the event is so the transcript says an attempt was
            // made, which is what stops a retry looking like a first try.
            //
            // Only reachable before anything was dispatched. Everything past
            // this block may already have changed the provider's state, and
            // calling that a failure is what would invite the duplicate.
            recordFailure(task: task, staged: staged, error: error)
            throw error
        }

        let response: ConnectorMutationHTTPResponse
        do {
            response = try await sender.send(request)
        } catch {
            // The request went out. Whether Jira filed the ticket before the
            // socket died is not knowable from here, and a timeout is the same
            // ambiguity wearing a different error. Quarantine rather than
            // retry: this used to fall into the catch above and re-arm Send.
            throw indeterminate(
                task: task,
                staged: staged,
                proposal: current,
                url: request.url,
                statusCode: 0,
                message: ConnectorMutationSecretRedaction.redacted(
                    error.localizedDescription,
                    authorizationHeader: request.authorizationHeader
                )
            )
        }

        if !(200...299).contains(response.statusCode) {
            // Scrubbed before it is looked at, never after. Everything below
            // either persists this string in a task event or writes it to the
            // audit log, and the connector credential is broker-held —
            // deliberately outside the run redaction scope — so the persistence
            // funnel cannot catch it on the way past. A provider or proxy that
            // reflects the submitted `Authorization` value would otherwise put
            // the credential in the store in cleartext.
            let message = ConnectorMutationSecretRedaction.redacted(
                Self.providerMessage(response.body),
                authorizationHeader: request.authorizationHeader
            )
            guard Self.isDefiniteRefusal(response.statusCode) else {
                // Anything that is neither success nor a definite client
                // refusal is ambiguous by nature. A `503` is usually the gateway
                // in front of Jira, and a gateway can time out on a request Jira
                // has already committed; a `3xx` ASTRA refused to follow says
                // even less.
                throw indeterminate(
                    task: task,
                    staged: staged,
                    proposal: current,
                    url: request.url,
                    statusCode: response.statusCode,
                    message: message
                )
            }
            // A definite refusal, so the reservation is given back and the
            // proposal stays sendable — the user can fix the field the provider
            // objected to and approve it again.
            Self.releaseSendReservation(stagedPath: staged.path)
            let error = ConnectorMutationCoordinatorError.requestFailed(
                statusCode: response.statusCode,
                message: message
            )
            recordFailure(task: task, staged: staged, error: error)
            throw error
        }

        // The write has happened. From here the only question is how well ASTRA
        // can describe it — never whether to try again.
        let receipt = Self.receipt(
            for: current, response: response, baseURL: request.url, authorization: authorization,
            authorizationHeader: request.authorizationHeader
        )
        do {
            try record(
                receipt,
                type: ConnectorMutationEventTypes.receipt,
                task: task,
                stagedPath: staged.path,
                operation: "connector_mutation_sent"
            )
        } catch {
            // A save failure here used to fall into the catch above, record a
            // *failure*, leave the proposal pending, and re-enable the send
            // button — so an unwritable store turned one approved ticket into
            // two real ones. The receipt is lost, which is bad; a duplicate
            // write is worse and is the one that cannot be undone.
            AuditLoggingSeam.required.audit(
                .dataStoreRecovered,
                category: "Tasks",
                fields: [
                    "operation": "connector_mutation_sent_unrecorded",
                    "service_type": receipt.serviceType,
                    "connector_operation": receipt.operation,
                    "status_code": String(receipt.statusCode),
                    "created_key": receipt.createdKey ?? "",
                    "error": error.localizedDescription
                ],
                level: .error
            )
            throw ConnectorMutationCoordinatorError.sentButNotRecorded(
                target: receipt.createdKey ?? receipt.target,
                reason: error.localizedDescription
            )
        }
        return receipt
    }

    /// Auto: sends a proposal the moment the broker staged it, and returns the
    /// receipt to the agent that proposed it.
    ///
    /// There is no later window. The proposal is recorded, prepared and sent
    /// in this one call, through the same `prepare` and `send` the review sheet
    /// uses — the digest re-read, the derived route, the re-resolved
    /// destination, the durable reservation before dispatch, and no resend of
    /// an ambiguous outcome — so nothing about it waits for the run to end,
    /// pass its checks, or be recovered after a crash. The record carries
    /// `.autoPolicy`, so any outcome retires it: a refusal goes back to the
    /// agent rather than waiting in the dock for a second attempt.
    ///
    /// `stagedPath` and `requestDigest` come from the broker's own write, never
    /// from the agent, and the bytes are re-read against that digest here.
    func sendWhenProposed(
        task: AgentTask,
        run: TaskRun,
        stagedPath: String,
        requestDigest: String,
        launchBaseURL: String,
        launchCredential: String,
        timeoutSeconds: TimeInterval? = nil
    ) async throws -> ConnectorMutationReceipt {
        let staged = try readStaged(task: task, path: stagedPath, digest: requestDigest)
        guard !ConnectorMutationRequirementResolver.recordedStagedPaths(task: task).contains(staged.path) else {
            throw ConnectorMutationCoordinatorError.staleProposal(
                "This proposal is already recorded on the task, so ASTRA will not send it from this request."
            )
        }
        let pending = TaskStagedConnectorMutation(
            runID: run.id,
            serviceType: staged.serviceType,
            operation: staged.operation,
            connectorID: staged.connectorID,
            connectorAlias: staged.connectorAlias,
            target: staged.target,
            summary: staged.summary,
            stagedPayloadPath: staged.path,
            requestDigest: staged.digest,
            authorization: .autoPolicy
        )
        // Claimed before the record exists, so no rebuild of the dock can see
        // the record without the claim and offer a review of a send in flight.
        Self.sendingWhenProposed.insert(staged.path)
        defer { Self.sendingWhenProposed.remove(staged.path) }
        do {
            try record(pending, type: ConnectorMutationEventTypes.staged, task: task, run: run,
                       operation: "connector_mutation_staged_auto")
        } catch {
            throw ConnectorMutationCoordinatorError.proposalNotRecorded(reason: error.localizedDescription)
        }

        var proposal: ConnectorMutationProposal?
        do {
            let prepared = try prepare(task: task, pending: pending)
            proposal = prepared
            // No sheet shows Auto where a write goes, so it goes only where the
            // run launched: a connector edited since then would carry this
            // run's proposal, with the current credential, to another host.
            // `send` re-resolves the connector against this same destination.
            let launched = Self.url(baseURL: launchBaseURL, path: prepared.requestPath)?.absoluteString
            guard launched == prepared.destinationURL else {
                throw ConnectorMutationCoordinatorError.connectorChangedSinceLaunch(
                    launched: launched ?? launchBaseURL, now: prepared.destinationURL
                )
            }
            // Nothing suspends between here and the request going out, so a
            // Stop is either seen here or came after the send.
            guard !StoppedRunRequests.wasStopped(run, task: task) else {
                throw ConnectorMutationCoordinatorError.runStopped
            }
            return try await send(
                task: task, proposal: prepared, authorization: .autoPolicy,
                launchCredential: launchCredential, timeoutSeconds: timeoutSeconds
            )
        } catch {
            retireIfStillPending(task: task, pending: pending, proposal: proposal, error: error)
            throw error
        }
    }

    /// Gives an Auto record the outcome its attempt did not record itself.
    ///
    /// `send` records what happens once it is past its first checks; `prepare`
    /// and `send`'s own entry checks record nothing, because for a proposal the
    /// user reviews a refusal there leaves it as reviewable as it was. An Auto
    /// record must not be left like that — the agent was already told — so it
    /// is closed here: as indeterminate when the error says the write may have
    /// happened, as a failure otherwise. Best effort, like `recordFailure`: the
    /// caller is already throwing what the agent needs to see.
    private func retireIfStillPending(
        task: AgentTask,
        pending: TaskStagedConnectorMutation,
        proposal: ConnectorMutationProposal?,
        error: Error
    ) {
        guard ConnectorMutationRequirementResolver.pendingMutations(task: task)
            .contains(where: { $0.stagedPayloadPath == pending.stagedPayloadPath }) else { return }
        let coordinatorError = error as? ConnectorMutationCoordinatorError
        if coordinatorError?.isTerminal == true {
            try? record(
                ConnectorMutationIndeterminateOutcome(
                    stagedPayloadPath: pending.stagedPayloadPath,
                    requestDigest: pending.requestDigest,
                    serviceType: pending.serviceType,
                    operation: pending.operation,
                    target: pending.target,
                    destinationURL: proposal?.destinationURL ?? "",
                    statusCode: 0,
                    message: error.localizedDescription
                ),
                type: ConnectorMutationEventTypes.indeterminate,
                task: task,
                stagedPath: pending.stagedPayloadPath,
                operation: "connector_mutation_indeterminate"
            )
        } else {
            // Marked before the event, and on disk: if the store that would not
            // take the failure send itself recorded will not take this one
            // either, the record stays pending, and without the mark the dock
            // would offer a manual send of what the agent was told to correct —
            // a second Jira write once the corrected one lands.
            Self.markReturnedToAgent(stagedPath: pending.stagedPayloadPath)
            do {
                try record(
                    ConnectorMutationFailure(
                        stagedPayloadPath: pending.stagedPayloadPath,
                        requestDigest: pending.requestDigest,
                        statusCode: coordinatorError?.statusCode ?? 0,
                        message: error.localizedDescription
                    ),
                    type: ConnectorMutationEventTypes.failed,
                    task: task,
                    stagedPath: pending.stagedPayloadPath,
                    operation: "connector_mutation_failed"
                )
            } catch {
                AuditLoggingSeam.required.audit(
                    .dataStoreRecovered,
                    category: "Tasks",
                    fields: [
                        "operation": "connector_mutation_auto_failure_unrecorded",
                        "service_type": pending.serviceType,
                        "connector_operation": pending.operation,
                        "error": error.localizedDescription
                    ],
                    level: .error
                )
            }
        }
    }

    /// Proposals this process is sending the moment they were proposed.
    ///
    /// Presentation only, and only for the seconds a dispatch is in flight: the
    /// record exists from before the request goes out, and without this the
    /// dock would offer "Review & send" for a write Auto is already making. The
    /// events stay the authority — once the send returns, its outcome retires
    /// the record and this set no longer holds it.
    private static var sendingWhenProposed: Set<String> = []

    /// The pending proposals the user can review now: every one except those
    /// Auto is sending at this moment.
    static func reviewable(_ pending: [TaskStagedConnectorMutation]) -> [TaskStagedConnectorMutation] {
        pending.filter { !sendingWhenProposed.contains($0.stagedPayloadPath) }
    }

    private func buildRequest(
        _ proposal: ConnectorMutationProposal,
        timeoutSeconds: TimeInterval? = nil,
        launchCredential: String? = nil
    ) throws -> ConnectorMutationHTTPRequest {
        let connector = try resolveConnector(proposal)
        guard let url = URL(string: proposal.destinationURL) else {
            throw ConnectorMutationCoordinatorError.invalidBaseURL(connector.baseURL)
        }
        // Checked again here, immediately before the credential is turned into
        // a header, because this is the line that decides whether it goes on
        // the wire. `resolveProposal` has already refused an unprotected
        // connector at review and at re-resolution, so reaching this is not
        // expected — which is exactly why it is worth stating: the gate must
        // hold even if a future caller builds a request by another route.
        try Self.requireProtectedTransport(connector)
        let credential = try credential(for: connector, alias: proposal.connectorAlias)
        // Auto: under the account the run launched with, read here where the
        // header is built, so a credential replaced at any point since launch
        // is refused rather than sent under.
        if let launchCredential, credential.fingerprint != launchCredential {
            throw ConnectorMutationCoordinatorError.credentialChangedSinceLaunch(alias: proposal.connectorAlias)
        }
        return ConnectorMutationHTTPRequest(
            url: url,
            method: proposal.requestMethod,
            body: proposal.requestBody,
            authorizationHeader: credential.header,
            timeoutSeconds: timeoutSeconds ?? URLSessionConnectorMutationSender.timeoutSeconds
        )
    }

    /// Refuses to put a credential on unprotected transport.
    ///
    /// Every other path that hands a connector credential to something —
    /// install, import, share, workspace config — runs
    /// `credentialTransportViolation` first, and the write path had grown up
    /// without it. A base URL is user-editable after the connector is created,
    /// so an `https://` connector that the agent composed a proposal against
    /// can be `http://` by the time it is approved, and the request built from
    /// it still carried `Authorization: Basic …` in the clear to whatever host
    /// the new URL named. The route check upstream constrains the *path*; only
    /// this constrains the scheme and the host.
    ///
    /// Loopback HTTP stays allowed, matching every other caller: a connector
    /// pointed at `127.0.0.1` is a local test instance, and the credential
    /// never leaves the machine.
    private static func requireProtectedTransport(_ connector: Connector) throws {
        guard ConnectorSecurityPolicy.credentialTransportViolation(
            baseURL: connector.baseURL,
            authMethod: connector.authMethod,
            credentialKeys: connector.credentialKeys
        ) != nil else { return }
        throw ConnectorMutationCoordinatorError.insecureTransport(
            alias: connector.name,
            url: connector.baseURL
        )
    }

    /// Resolves the connector by the UUID recorded in the envelope.
    ///
    /// The envelope is agent-writable, so this deliberately re-checks the
    /// service type: without it, a rewritten `connector_id` could point the
    /// approved Jira payload at whichever connector holds the most useful
    /// credential. What the user saw named this connector; what is sent must
    /// use it.
    private func resolveConnector(connectorID: String, serviceType: String) throws -> Connector {
        guard let id = UUID(uuidString: connectorID) else {
            throw ConnectorMutationCoordinatorError.connectorNotFound(connectorID)
        }
        let descriptor = FetchDescriptor<Connector>(predicate: #Predicate { $0.id == id })
        guard let connector = try? modelContext.fetch(descriptor).first else {
            throw ConnectorMutationCoordinatorError.connectorNotFound(connectorID)
        }
        let found = connector.serviceType.lowercased()
        guard found == serviceType.lowercased() else {
            throw ConnectorMutationCoordinatorError.connectorServiceMismatch(
                expected: serviceType,
                found: found
            )
        }
        return connector
    }

    private func resolveConnector(
        _ staged: ConnectorMutationStaging.StagedConnectorMutation
    ) throws -> Connector {
        try resolveConnector(connectorID: staged.connectorID, serviceType: staged.serviceType)
    }

    private func resolveConnector(_ proposal: ConnectorMutationProposal) throws -> Connector {
        try resolveConnector(connectorID: proposal.connectorID, serviceType: proposal.serviceType)
    }

    /// Reads the credential out of the Keychain and turns it into a header.
    ///
    /// Service-typed rather than generic: an auth scheme guessed from
    /// `authMethod` would be a scheme no one reviewed. A service without an
    /// entry here cannot be committed, which is the same default-deny the read
    /// gates use.
    private func credential(for connector: Connector, alias: String) throws -> (header: String, fingerprint: String) {
        let credentials = connector.credentials(store: secretStore)
        func value(_ names: [String]) -> String? {
            for name in names {
                let match = credentials.first { $0.key.caseInsensitiveCompare(name) == .orderedSame }?.value
                if let match, !match.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return match
                }
            }
            return nil
        }
        switch connector.serviceType.lowercased() {
        case "jira":
            guard let email = value(["JIRA_EMAIL", "EMAIL"]),
                  let token = value(["JIRA_API_TOKEN", "API_TOKEN", "TOKEN"]) else {
                throw ConnectorMutationCoordinatorError.missingCredential(alias)
            }
            return (
                header: "Basic \(Data("\(email):\(token)".utf8).base64EncodedString())",
                fingerprint: ConnectorCredentialFingerprint.jira(email: email, token: token)
            )
        default:
            throw ConnectorMutationCoordinatorError.unsupportedOperation(
                serviceType: connector.serviceType,
                operation: "authentication"
            )
        }
    }

    private static func url(baseURL: String, path: String) -> URL? {
        guard var url = URL(string: baseURL.trimmingCharacters(in: .whitespacesAndNewlines)),
              ["http", "https"].contains(url.scheme?.lowercased() ?? "") else {
            return nil
        }
        for segment in path.split(separator: "/") {
            url.appendPathComponent(String(segment))
        }
        return url
    }

    /// What the write's answer may put on a receipt — which is stored, shown,
    /// and returned to the agent through the broker. A success body can reflect
    /// the credential as surely as an error body (`ConnectorMutationSecretRedaction`),
    /// so it is scrubbed before it is read, and only values of the shape each
    /// field must have are kept: an issue key, a numeric comment id, a link on
    /// the connector's own host.
    private static func receipt(
        for proposal: ConnectorMutationProposal,
        response: ConnectorMutationHTTPResponse,
        baseURL: URL,
        authorization: ExternalActionAuthorization,
        authorizationHeader: String
    ) -> ConnectorMutationReceipt {
        let body = ConnectorMutationSecretRedaction.redacted(response.body, authorizationHeader: authorizationHeader)
        let object = (try? JSONSerialization.jsonObject(with: Data(body.utf8))) as? [String: Any]
        // A created issue names itself in the response. A comment, an update and
        // a transition act on a ticket the proposal already addressed, and their
        // answers are a comment record or an empty `204` — so the ticket comes
        // from the route, which ASTRA derived and the user read, rather than
        // from a body that may not exist. A key in such an answer (a proxy's
        // wrapper, say) names nothing ASTRA sent to, and is never taken.
        let routeKey = ConnectorMutationOperations
            .definition(serviceType: proposal.serviceType, operation: proposal.operation)?
            .issueKey(inResolvedPath: proposal.requestPath)
        let createdKey = routeKey == nil
            ? (object?["key"] as? String).flatMap { JiraHostControlOperations.isValidIssueKey($0) ? $0 : nil }
            : nil
        let commentID = proposal.operation == "add_comment"
            ? (object?["id"] as? String).flatMap { !$0.isEmpty && $0.allSatisfy(\.isASCII) && $0.allSatisfy(\.isNumber) ? $0 : nil }
            : nil
        let browseURL = (createdKey ?? routeKey).flatMap { key -> String? in
            var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)
            components?.user = nil
            components?.password = nil
            components?.fragment = nil
            components?.path = "/browse/\(key)"
            components?.query = nil
            if let commentID {
                components?.queryItems = [URLQueryItem(name: "focusedCommentId", value: commentID)]
            }
            return components?.url?.absoluteString
        }
        return ConnectorMutationReceipt(
            stagedPayloadPath: proposal.stagedPayloadPath,
            requestDigest: proposal.requestDigest,
            serviceType: proposal.serviceType,
            operation: proposal.operation,
            target: proposal.target,
            destinationURL: proposal.destinationURL,
            statusCode: response.statusCode,
            createdKey: createdKey,
            createdURL: browseURL ?? (object?["self"] as? String).flatMap { link -> String? in
                // On the connector's own host, and only as scheme, host and
                // path: user info, a query or a fragment can carry a session
                // or a credential, and the receipt reaches the agent.
                guard var components = URLComponents(string: link),
                      components.host?.lowercased() == baseURL.host?.lowercased() else { return nil }
                components.user = nil
                components.password = nil
                components.query = nil
                components.fragment = nil
                return components.url?.absoluteString
            },
            authorization: authorization
        )
    }

    /// Trims a provider error body to something a person can read in a sheet.
    /// Whether this status is the provider stating, on the record, that it did
    /// not act — the only thing that may re-arm Send.
    ///
    /// Nearly all of `4xx` qualifies: a `400` is a malformed field, a `403` is
    /// permission, a `404` is a project that does not exist, and none of them
    /// leave a ticket behind. The timeout-shaped ones do not qualify, because
    /// they are reported by whatever gave up waiting rather than by the service
    /// that would have done the work:
    ///
    /// - `408` is a gateway saying the exchange took too long. It may have
    ///   forwarded the `POST` to Jira first, and Jira may have completed it.
    /// - `425` says the request may have been replayed, which is the same
    ///   ambiguity stated from the other side.
    ///
    /// Retrying either is how the duplicate the indeterminate path exists to
    /// prevent gets created anyway.
    static func isDefiniteRefusal(_ statusCode: Int) -> Bool {
        guard (400...499).contains(statusCode) else { return false }
        return statusCode != 408 && statusCode != 425
    }

    private static func providerMessage(_ body: String) -> String {
        if let object = try? JSONSerialization.jsonObject(with: Data(body.utf8)) as? [String: Any] {
            if let messages = object["errorMessages"] as? [String], !messages.isEmpty {
                return messages.joined(separator: " ")
            }
            if let errors = object["errors"] as? [String: Any], !errors.isEmpty {
                return errors.map { "\($0.key): \($0.value)" }.sorted().joined(separator: " ")
            }
        }
        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "no response body" : String(trimmed.prefix(500))
    }

    /// Records an attempt that did not change anything, so the transcript shows
    /// a retry is a retry.
    ///
    /// `try?` on purpose: the caller is already throwing something the user
    /// needs to see, and losing the audit line is a worse outcome to swap it
    /// for. Nothing was sent, so nothing is at stake if it does not save.
    private func recordFailure(
        task: AgentTask,
        staged: ConnectorMutationStaging.StagedConnectorMutation,
        error: Error
    ) {
        try? record(
            ConnectorMutationFailure(
                stagedPayloadPath: staged.path,
                requestDigest: staged.digest,
                statusCode: (error as? ConnectorMutationCoordinatorError)?.statusCode ?? 0,
                message: error.localizedDescription
            ),
            type: ConnectorMutationEventTypes.failed,
            task: task,
            stagedPath: staged.path,
            operation: "connector_mutation_failed"
        )
    }

    /// Quarantines a dispatch whose outcome ASTRA cannot determine, and returns
    /// the error to throw.
    ///
    /// Returns rather than throws so its call sites read `throw
    /// indeterminate(...)` — one statement, with no way to record the quarantine
    /// and then keep going into the success path.
    ///
    /// The reservation is deliberately *not* released. It is the only thing
    /// standing between an ambiguous outcome and a duplicate write after a
    /// relaunch, and it costs nothing but a file the user can delete.
    private func indeterminate(
        task: AgentTask,
        staged: ConnectorMutationStaging.StagedConnectorMutation,
        proposal: ConnectorMutationProposal,
        url: URL,
        statusCode: Int,
        message: String
    ) -> ConnectorMutationCoordinatorError {
        try? record(
            ConnectorMutationIndeterminateOutcome(
                stagedPayloadPath: staged.path,
                requestDigest: staged.digest,
                serviceType: proposal.serviceType,
                operation: proposal.operation,
                target: proposal.target,
                destinationURL: proposal.destinationURL,
                statusCode: statusCode,
                message: message
            ),
            type: ConnectorMutationEventTypes.indeterminate,
            task: task,
            stagedPath: staged.path,
            operation: "connector_mutation_indeterminate"
        )
        // Logged as well as recorded. The task event retires the row; this is
        // what someone reading the audit log after a support report sees, and
        // "may have been written" is the sentence they need.
        AuditLoggingSeam.required.audit(
            .dataStoreRecovered,
            category: "Tasks",
            fields: [
                "operation": "connector_mutation_indeterminate",
                "service_type": proposal.serviceType,
                "connector_operation": proposal.operation,
                "destination_url": url.absoluteString,
                "status_code": String(statusCode),
                "error": message
            ],
            level: .error
        )
        return .dispatchedWithoutConfirmation(target: proposal.target, reason: message)
    }

    private func record<T: Encodable>(
        _ payload: T,
        type: String,
        task: AgentTask,
        stagedPath: String,
        operation: String
    ) throws {
        try record(payload, type: type, task: task, run: run(for: task, stagedPath: stagedPath), operation: operation)
    }

    private func record<T: Encodable>(
        _ payload: T,
        type: String,
        task: AgentTask,
        run: TaskRun?,
        operation: String
    ) throws {
        let previousUpdatedAt = task.updatedAt
        let event = TaskEvent.structuredPayloadEvent(
            task: task,
            type: type,
            payload: payload,
            run: run
        )
        modelContext.insert(event)
        do {
            try durableEventSave(task.workspace, modelContext, task.id, ["operation": operation])
        } catch {
            modelContext.delete(event)
            task.updatedAt = previousUpdatedAt
            throw error
        }
    }

    /// Retires a proposal without sending it.
    ///
    /// The staged file is left on disk on purpose. Declining says "not this",
    /// not "destroy the evidence" — the user may want to read what the agent
    /// composed, and `recordedStagedPaths` already stops a declined proposal
    /// reappearing on the next scan. Re-proposing the same ticket afterwards is
    /// a new file and therefore a new review, which is the point: the user said
    /// no to that request, not to the sentence it contained.
    func decline(task: AgentTask, proposal: ConnectorMutationProposal) throws {
        // A send that claimed this proposal may already have gone out — the
        // review can be open in more than one place — so a decline recorded
        // now would sit beside the write it claims to refuse.
        guard !Self.hasBeenSent(stagedPath: proposal.stagedPayloadPath) else {
            throw ConnectorMutationCoordinatorError.alreadySent(proposal.target)
        }
        try record(
            ConnectorMutationDecision(
                stagedPayloadPath: proposal.stagedPayloadPath,
                requestDigest: proposal.requestDigest
            ),
            type: ConnectorMutationEventTypes.declined,
            task: task,
            stagedPath: proposal.stagedPayloadPath,
            operation: "connector_mutation_declined"
        )
    }

    /// Retires a proposal that could not be opened for review.
    ///
    /// Without this the dock had a state it could not leave. `prepare` fails on
    /// a staged file that is missing, edited, or already claimed by a send whose
    /// outcome was never recorded, and it recorded nothing — so the pending
    /// event survived, the dock offered the same broken review again on the next
    /// pass, and because a connector-mutation row outranks corrections and
    /// advisories it sat on top of the rows the user could still act on. An
    /// alert with only "OK" is not an exit.
    ///
    /// Takes the pending record rather than a `ConnectorMutationProposal`,
    /// because the reason this is being called is that no proposal could be
    /// built. The digest recorded is the one the proposal was staged with, which
    /// is what makes the event line up with the `staged` event it retires — not
    /// a digest of whatever is on disk now, which may be exactly the thing that
    /// went wrong.
    ///
    /// The staged file is left alone, like `decline`. ASTRA could not read it,
    /// so deleting it would destroy the evidence for a report that ASTRA lost a
    /// proposal.
    func quarantine(
        task: AgentTask,
        pending: TaskStagedConnectorMutation,
        reason: String
    ) throws {
        try record(
            ConnectorMutationQuarantine(
                stagedPayloadPath: pending.stagedPayloadPath,
                requestDigest: pending.requestDigest,
                serviceType: pending.serviceType,
                operation: pending.operation,
                target: pending.target,
                reason: reason
            ),
            type: ConnectorMutationEventTypes.quarantined,
            task: task,
            stagedPath: pending.stagedPayloadPath,
            operation: "connector_mutation_quarantined"
        )
        AuditLoggingSeam.required.audit(
            .dataStoreRecovered,
            category: "Tasks",
            fields: [
                "operation": "connector_mutation_quarantined",
                "service_type": pending.serviceType,
                "connector_operation": pending.operation,
                "target": pending.target,
                "reason": reason
            ],
            level: .warning
        )
    }

    private func run(for task: AgentTask, stagedPath: String) -> TaskRun? {
        guard let runID = ConnectorMutationRequirementResolver
            .pendingMutations(task: task)
            .first(where: { $0.stagedPayloadPath == stagedPath })?
            .runID else {
            return nil
        }
        return task.runs.first { $0.id == runID }
    }

    // MARK: - Send-once

    /// Staged files whose write this process has already performed.
    ///
    /// A coordinator is constructed per action, so the guard has to outlive the
    /// instance. It is checked before the sheet opens and again before the
    /// request goes out.
    private static var sentStagedPaths: Set<String> = []

    /// Extension marking a staged proposal as claimed for sending.
    ///
    /// The in-memory set does not survive a relaunch, and the cases it exists
    /// for — a receipt that could not be saved, a dispatch with no answer — are
    /// exactly the cases where the durable record is missing, so a restart would
    /// otherwise offer the write again. This marker is written to the same
    /// directory the envelope came from, which is agent-writable: an agent could
    /// delete it, but deleting it only re-exposes its *own* proposal for a
    /// second review by the user, so it buys an agent nothing it could not get
    /// by staging a second proposal.
    private static let sentMarkerExtension = "sent"

    private static func sentMarkerPath(stagedPath: String) -> String {
        stagedPath + "." + sentMarkerExtension
    }

    static func hasBeenSent(stagedPath: String, fileManager: FileManager = .default) -> Bool {
        sentStagedPaths.contains(stagedPath)
            || fileManager.fileExists(atPath: sentMarkerPath(stagedPath: stagedPath))
    }

    // MARK: - Returned to the agent

    /// Auto proposals whose one attempt failed, the agent having been told.
    /// The event that retires one is the authority; this mark is what still
    /// holds when that event could not be saved, beside the envelope like the
    /// send claim and for the same reason: deleting it only re-exposes the
    /// agent's own proposal to the user's review.
    private static var returnedStagedPaths: Set<String> = []
    private static let returnedMarkerExtension = "returned"

    /// Any entry at the marker's name counts, read without following it: a
    /// link the agent planted there can only keep its own proposal off the
    /// dock, never point ASTRA's check somewhere else.
    static func wasReturnedToAgent(stagedPath: String, fileManager: FileManager = .default) -> Bool {
        returnedStagedPaths.contains(stagedPath)
            || (try? fileManager.attributesOfItem(atPath: stagedPath + "." + returnedMarkerExtension)) != nil
    }

    /// Best effort on disk, always in memory: a mark that cannot be written
    /// still holds for this launch, and the audit line says it was needed.
    ///
    /// The folder is agent-writable and staged names are predictable, so the
    /// marker is never opened by a path ASTRA would follow: the staging
    /// directory is opened without following a link, and the marker is
    /// created inside it, exclusively and without following one. A link
    /// planted at either name makes the write fail; nothing outside is opened.
    private static func markReturnedToAgent(stagedPath: String) {
        returnedStagedPaths.insert(stagedPath)
        let markerName = URL(fileURLWithPath: stagedPath).lastPathComponent + "." + returnedMarkerExtension
        let directoryDescriptor = openStagingDirectory(of: stagedPath)
        guard directoryDescriptor >= 0 else { return }
        defer { close(directoryDescriptor) }
        let descriptor = markerName.withCString {
            openat(directoryDescriptor, $0, O_CREAT | O_EXCL | O_NOFOLLOW | O_WRONLY | O_CLOEXEC, 0o600)
        }
        guard descriptor >= 0 else { return }
        try? writeAll(descriptor: descriptor, bytes: Array("returned\n".utf8))
        fsync(descriptor)
        close(descriptor)
        fsync(directoryDescriptor)
    }

    /// Claims the send on disk, before it happens, and refuses to proceed if the
    /// claim cannot be made durable.
    ///
    /// The order is the fix. The marker used to be written after the provider
    /// accepted, wrapped in `try?`, which meant the one situation it was built
    /// for — an unwritable task folder losing the receipt — was also the
    /// situation in which the marker silently failed to appear. Restart, and the
    /// still-pending event offered the same proposal for a second POST.
    ///
    /// Claiming first inverts which way the uncertainty falls. If the claim
    /// fails, nothing is dispatched and the proposal is untouched; the user sees
    /// a plain "not sent, fix the disk" and can try again. If it succeeds,
    /// ASTRA's promise not to send twice is on disk before there is anything to
    /// be wrong about.
    ///
    /// `O_CREAT | O_EXCL` rather than exists-then-write, so two coordinators
    /// racing the same proposal are settled in the kernel: one creates the
    /// marker, the other gets `EEXIST` and is told the proposal is already
    /// claimed. `fsync` before returning, because a claim still sitting in the
    /// page cache is not a claim that survives the crash it exists for.
    ///
    /// Through the staging directory's own descriptor, never the marker's path:
    /// the directory is agent-writable, and Auto reaches this with no one
    /// watching, so a directory swapped for a link after the envelope was read
    /// fails the claim — nothing sent — instead of creating a file wherever
    /// the link points.
    static func reserveSend(stagedPath: String, target: String) throws {
        let markerName = URL(fileURLWithPath: stagedPath).lastPathComponent + "." + sentMarkerExtension
        let directoryDescriptor = openStagingDirectory(of: stagedPath)
        guard directoryDescriptor >= 0 else {
            throw ConnectorMutationCoordinatorError.sendNotReserved(reason: Self.describe(errno: errno))
        }
        defer { close(directoryDescriptor) }
        let descriptor = markerName.withCString {
            openat(directoryDescriptor, $0, O_CREAT | O_EXCL | O_NOFOLLOW | O_WRONLY | O_CLOEXEC, 0o600)
        }
        guard descriptor >= 0 else {
            let code = errno
            if code == EEXIST {
                sentStagedPaths.insert(stagedPath)
                throw ConnectorMutationCoordinatorError.alreadySent(target)
            }
            throw ConnectorMutationCoordinatorError.sendNotReserved(reason: Self.describe(errno: code))
        }
        do {
            try writeAll(descriptor: descriptor, bytes: Array("sent\n".utf8))
            guard fsync(descriptor) == 0 else { throw Self.posixError() }
        } catch {
            close(descriptor)
            // The claim is not durable, so it must not be left behind either: a
            // marker this call did not commit would block a send that never
            // happened.
            _ = markerName.withCString { unlinkat(directoryDescriptor, $0, 0) }
            throw ConnectorMutationCoordinatorError.sendNotReserved(reason: error.localizedDescription)
        }
        close(descriptor)
        // The file's contents are durable; this is what makes its *name* so.
        // Unchecked, unlike the two above: on APFS the directory entry lands
        // with the file, and there is no useful recovery from failing here
        // other than the in-memory set that already covers this launch.
        fsync(directoryDescriptor)
        sentStagedPaths.insert(stagedPath)
    }

    /// Gives a claim back, for the one outcome that is not ambiguous: the
    /// provider answered, on the record, that it did not act. Removed through
    /// the staging directory's descriptor, so a swapped directory removes
    /// nothing outside it.
    static func releaseSendReservation(stagedPath: String) {
        sentStagedPaths.remove(stagedPath)
        let markerName = URL(fileURLWithPath: stagedPath).lastPathComponent + "." + sentMarkerExtension
        let directoryDescriptor = openStagingDirectory(of: stagedPath)
        guard directoryDescriptor >= 0 else { return }
        defer { close(directoryDescriptor) }
        _ = markerName.withCString { unlinkat(directoryDescriptor, $0, 0) }
    }

    /// The directory a staged envelope sits in, opened without following a
    /// link, or -1 with `errno` set. Markers are created and removed only
    /// through it: the folder is agent-writable, and a path reopened by name
    /// could have been swapped for a link to anywhere.
    private static func openStagingDirectory(of stagedPath: String) -> Int32 {
        URL(fileURLWithPath: stagedPath).deletingLastPathComponent().path.withCString {
            open($0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        }
    }

    /// A full write, or a thrown error. `write(2)` is allowed to be partial and
    /// is allowed to be interrupted, and a marker holding half of "sent" is a
    /// marker that was never really written.
    private static func writeAll(descriptor: Int32, bytes: [UInt8]) throws {
        var offset = 0
        while offset < bytes.count {
            let written = bytes.withUnsafeBufferPointer { buffer in
                Darwin.write(descriptor, buffer.baseAddress! + offset, bytes.count - offset)
            }
            if written < 0 {
                if errno == EINTR { continue }
                throw posixError()
            }
            offset += written
        }
    }

    private static func posixError() -> NSError {
        NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [
            NSLocalizedDescriptionKey: describe(errno: errno)
        ])
    }

    private static func describe(errno code: Int32) -> String {
        String(cString: strerror(code))
    }

    /// Test seam. Production never forgets a send.
    static func resetSentStagedPathsForTesting() {
        sentStagedPaths.removeAll()
        returnedStagedPaths.removeAll()
    }

    /// Re-indented for reading. Falls back to the exact bytes rather than an
    /// apology: an unreadable body still has to be visible, because it is still
    /// what would be sent.
    private static func readableJSON(_ data: Data) -> String {
        guard let object = try? JSONSerialization.jsonObject(with: data),
              let pretty = try? JSONSerialization.data(
                withJSONObject: object,
                options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
              ),
              let text = String(data: pretty, encoding: .utf8) else {
            return String(data: data, encoding: .utf8) ?? "<unreadable payload>"
        }
        return text
    }
}

/// The record that a proposal was retired without ever being readable.
///
/// Carries the scope fields as well as the pointer, because unlike a decline
/// there is no readable payload behind this event: if the transcript is going to
/// say anything at all about what was lost, it has to say it here.
struct ConnectorMutationQuarantine: Codable, Sendable, Equatable {
    let version: Int
    let stagedPayloadPath: String
    let requestDigest: String
    let serviceType: String
    let operation: String
    let target: String
    /// Why `prepare` refused, in the words the user was shown.
    let reason: String

    init(
        stagedPayloadPath: String,
        requestDigest: String,
        serviceType: String,
        operation: String,
        target: String,
        reason: String
    ) {
        version = 1
        self.stagedPayloadPath = stagedPayloadPath
        self.requestDigest = requestDigest
        self.serviceType = serviceType
        self.operation = operation
        self.target = target
        self.reason = reason
    }
}

struct ConnectorMutationDecision: Codable, Sendable, Equatable {
    let version: Int
    let stagedPayloadPath: String
    let requestDigest: String

    init(stagedPayloadPath: String, requestDigest: String) {
        version = 2
        self.stagedPayloadPath = stagedPayloadPath
        self.requestDigest = requestDigest
    }
}
