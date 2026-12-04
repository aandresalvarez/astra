import Foundation
import SwiftData
import ASTRACore
import ASTRALogging
import ASTRAModels
import HostControlToolSupport

/// ASTRA's answer to a broker asking it to act outside the machine, for one run.
///
/// Bound when the run launches, to the task, the run, and the user-facing level
/// the run launched with (`RunPermissionManifest.policyLevel`), so a request can
/// choose none of them and switching the task's level mid-run changes nothing
/// the run already asked. `ExternalActionPolicy` decides: where the level asks,
/// nothing happens here and the user reviews the proposal after the run, as
/// before; where it does not, the write is sent now, through the same services
/// the review sheets use, and its receipt is the agent's tool result. A
/// connector the launch held back is opened for a read on the same terms.
@MainActor
final class BrokeredExternalActionHandler {
    typealias CoordinatorFactory = @MainActor (ModelContext) -> ConnectorMutationCoordinator
    typealias ReviewServiceFactory = @MainActor (ModelContext) -> GitHubReviewPublicationService
    typealias ChangeServiceFactory = @MainActor (ModelContext) -> GitHubChangeService
    typealias GrantPersistence = @MainActor (AgentTask, ModelContext) -> Bool

    /// Whether this run's level opens a connector without asking.
    nonisolated let mayAllowHeldBackConnectors: Bool

    private let modelContext: ModelContext
    private let taskID: UUID
    private let runID: UUID
    private let policyLevel: AgentPolicyLevel
    private let makeCoordinator: CoordinatorFactory
    private let makeReviewService: ReviewServiceFactory
    private let makeChangeService: ChangeServiceFactory
    private let persistGrant: GrantPersistence
    /// The one-time approvals this run launched with: what the user allowed in
    /// answer to a permission card, which is how a level that asks lets a
    /// GitHub change through.
    private let approvalGrants: [PermissionGrant]

    init(
        modelContext: ModelContext,
        taskID: UUID,
        runID: UUID,
        policyLevel: AgentPolicyLevel,
        approvalGrants: [PermissionGrant] = [],
        makeCoordinator: @escaping CoordinatorFactory = { ConnectorMutationCoordinator(modelContext: $0) },
        makeReviewService: @escaping ReviewServiceFactory = { GitHubReviewPublicationService(modelContext: $0) },
        makeChangeService: @escaping ChangeServiceFactory = { GitHubChangeService(modelContext: $0) },
        persistGrant: @escaping GrantPersistence = BrokeredCredentialApprovalDiscovery.saveAutoGrant
    ) {
        self.modelContext = modelContext
        self.taskID = taskID
        self.runID = runID
        self.policyLevel = policyLevel
        self.makeCoordinator = makeCoordinator
        self.makeReviewService = makeReviewService
        self.makeChangeService = makeChangeService
        self.persistGrant = persistGrant
        self.approvalGrants = approvalGrants
        mayAllowHeldBackConnectors = !ExternalActionPolicy.asksUser(for: .connectorCredentialUse, level: policyLevel)
    }

    /// Auto asks nothing, so a connector this run reads from is allowed for the
    /// task at that moment: saved first, then noted in the chat, then used. Only
    /// while the run is still going; one that has ended is the run boundary's.
    func allowHeldBackConnector(_ withholding: BrokeredConnectorCredentialWithholding) -> Bool {
        guard mayAllowHeldBackConnectors,
              let task = task(),
              let run = task.runs.first(where: { $0.id == runID }),
              run.status == .running else {
            return false
        }
        return BrokeredCredentialApprovalDiscovery.allowDuringRun(
            withholding,
            task: task,
            run: run,
            modelContext: modelContext,
            persist: persistGrant
        )
    }

    func sendStagedConnectorMutation(_ request: StagedConnectorMutationRequest) async -> BrokeredExternalActionOutcome {
        guard !ExternalActionPolicy.asksUser(for: .connectorMutation, level: policyLevel) else {
            return .awaitingReview
        }
        // A run ASTRA cannot find has no record to send under; the file stays
        // where the run-boundary scan offers it for review.
        guard let task = task(), let run = task.runs.first(where: { $0.id == runID }) else {
            return .awaitingReview
        }
        do {
            let receipt = try await makeCoordinator(modelContext).sendWhenProposed(
                task: task,
                run: run,
                stagedPath: request.stagedPath,
                requestDigest: request.requestDigest,
                launchBaseURL: request.connectorBaseURL,
                launchCredential: request.credentialFingerprint,
                timeoutSeconds: request.timeoutSeconds.map(Self.sendTimeout)
            )
            return .performed(BrokeredExternalActionReceipt(identifier: receipt.createdKey, url: receipt.createdURL))
        } catch let error as ConnectorMutationCoordinatorError {
            audit("connector_mutation_auto_send_refused", error: error, uncertain: error.isTerminal)
            switch error {
            case .proposalNotRecorded:
                // Nothing went out and nothing is recorded, so the staged file
                // is what the run-boundary scan finds and offers for review.
                return .awaitingReview
            default:
                return error.isTerminal
                    ? .uncertain(message: error.localizedDescription)
                    : .refused(message: error.localizedDescription)
            }
        } catch {
            audit("connector_mutation_auto_send_refused", error: error, uncertain: false)
            return .refused(message: error.localizedDescription)
        }
    }

    func postGitHubReview(_ request: GitHubReviewPostRequest) async -> BrokeredExternalActionOutcome {
        guard let task = task() else { return .awaitingReview }
        guard !ExternalActionPolicy.asksUser(for: .githubReviewPublication, level: policyLevel) else {
            // The reply tells the agent the user will see this exact review,
            // so the sheet is pointed at it. Nothing is posted. That promise
            // holds only once the file and its digest are recorded: without the
            // record the sheet could offer whatever the file holds later, so a
            // request that cannot be saved is refused rather than promised.
            do {
                try makeReviewService(modelContext).recordReviewRequest(
                    task: task,
                    fileName: request.fileName,
                    contentDigest: request.contentDigest,
                    run: task.runs.first { $0.id == runID }
                )
            } catch {
                audit("github_review_request_unrecorded", error: error, uncertain: false)
                return .refused(message: "ASTRA could not record which review you asked to post, so it is not "
                    + "offered to the user as that review (\(error.localizedDescription)). Ask again.")
            }
            return .awaitingReview
        }
        // The run the broker was bound to, as the connector path requires: a
        // post outliving the wait must not record onto a later run, and one
        // ASTRA cannot find has none to record under, so nothing is posted
        // and the review is left for the sheet.
        guard let run = task.runs.first(where: { $0.id == runID }) else {
            return .awaitingReview
        }
        do {
            let record = try await makeReviewService(modelContext).publishWhenRequested(
                task: task,
                fileName: request.fileName,
                contentDigest: request.contentDigest,
                run: run
            )
            return .performed(BrokeredExternalActionReceipt(
                identifier: record.reviewID.map { "review \($0)" },
                url: record.reviewURL
            ))
        } catch let error as GitHubReviewPublicationError {
            let uncertain: Bool = switch error {
            case .alreadyDispatched, .uncertain, .receiptPersistenceFailed: true
            default: false
            }
            audit("github_review_auto_post_refused", error: error, uncertain: uncertain)
            return uncertain ? .uncertain(message: error.localizedDescription) : .refused(message: error.localizedDescription)
        } catch {
            // Before dispatch was recorded — a failed check against GitHub, or
            // a store that would not take the dispatch record — so nothing was
            // posted.
            audit("github_review_auto_post_refused", error: error, uncertain: false)
            return .refused(message: error.localizedDescription)
        }
    }

    /// A GitHub change the user asked for. In Auto it is made now. Where the
    /// level asks, it is made only once the user allowed a permission card
    /// naming this exact change (`GitHubChangeApproval`); until then it is
    /// recorded, so the run's end can ask about it, and nothing is sent.
    /// `askedAt` is when the tool asked (see `GitHubChangeService.perform`).
    func makeGitHubChange(
        _ request: GitHubChangeRequest,
        askedAt: Date? = nil
    ) async -> BrokeredExternalActionOutcome {
        // The run the broker was bound to, as the other writes require: a
        // change is recorded under it, and asked about when it ends.
        guard let task = task(), let run = task.runs.first(where: { $0.id == runID }) else {
            return .refused(message: "ASTRA could not find the run that asked for this change, so nothing was "
                + "changed on GitHub.")
        }
        let service = makeChangeService(modelContext)
        let authorization: ExternalActionAuthorization
        if !ExternalActionPolicy.asksUser(for: request.change.externalActionKind, level: policyLevel) {
            authorization = .autoPolicy
        } else if GitHubChangeApproval.isApproved(request, task: task, grants: approvalGrants) {
            authorization = .userReviewed
        } else {
            // The asking happens when the run ends. A request that reaches
            // ASTRA after that would be recorded where no card names it.
            guard GitHubChangeService.isOpen(run, task: task) else {
                return .refused(message: GitHubChangeService.endedRunMessage)
            }
            // The user is asked only about a change that can be made: text
            // GitHub would not take is refused now, not after they allowed it.
            do {
                _ = try GitHubChangeService.readContent(task: task, request: request)
            } catch {
                return .refused(message: error.localizedDescription)
            }
            // Nor about a comment or a reply ASTRA would then decline to
            // send twice.
            if let held = GitHubChangeService.repeatRefusal(of: request, task: task) {
                return held.isUncertain
                    ? .uncertain(message: held.localizedDescription)
                    : .refused(message: held.localizedDescription)
            }
            if let file = GitHubChangeApproval.fileNamedWithOtherText(by: request, task: task, run: run) {
                return .refused(message: "\(file) was the text of another GitHub change that is waiting for the "
                    + "user's answer, and it holds other text now, so that change can no longer be made as asked. "
                    + "Nothing was changed. Each change keeps its own file until it is made: write this text to a "
                    + "file with another name and ask again, and put the earlier text back in \(file) if that "
                    + "change is still wanted.")
            }
            guard GitHubChangeApproval.hasRoom(for: request, task: task, run: run) else {
                return .refused(message: "ASTRA asks the user about at most "
                    + "\(GitHubChangeApproval.maximumChangesPerRequest) GitHub changes at a time, and that many are "
                    + "already waiting for their answer. Nothing was changed. End your turn so the user can answer, "
                    + "and ask for the rest after that.")
            }
            // The reply tells the agent the user will be asked about this
            // change. That holds only once the request is recorded, so one
            // that cannot be saved is refused rather than promised.
            do {
                try service.recordRequest(task: task, request: request, run: run)
            } catch {
                audit("github_change_request_unrecorded", error: error, uncertain: false)
                return .refused(message: "ASTRA could not record this request, so the user would not be asked "
                    + "about it (\(error.localizedDescription)). Ask again.")
            }
            return .awaitingReview
        }
        do {
            let record = try await service.perform(
                task: task, request: request, run: run, authorization: authorization, askedAt: askedAt
            )
            return .performed(BrokeredExternalActionReceipt(identifier: nil, url: record.url))
        } catch let error as GitHubChangeError {
            audit("github_change_refused", error: error, uncertain: error.isUncertain)
            return error.isUncertain
                ? .uncertain(message: error.localizedDescription)
                : .refused(message: error.localizedDescription)
        } catch {
            // Thrown before anything was dispatched: a file that could not be
            // written for `gh`, or text that could not be encoded.
            audit("github_change_refused", error: error, uncertain: false)
            return .refused(message: error.localizedDescription)
        }
    }

    /// The caller's timeout, kept inside the broker's wait: a send that
    /// outlived it would answer "not known yet" for a write that finished.
    /// Below, only the broker's own one-second floor: a caller that asked for
    /// two seconds is not kept waiting on a write for five.
    static let longestSendSeconds = BrokeredExternalActionBridge.defaultTimeoutSeconds - 30

    nonisolated static func sendTimeout(_ requested: TimeInterval) -> TimeInterval {
        min(max(requested, 1), longestSendSeconds)
    }

    private func task() -> AgentTask? {
        let taskID = taskID
        var descriptor = FetchDescriptor<AgentTask>(predicate: #Predicate { $0.id == taskID })
        descriptor.fetchLimit = 1
        return try? modelContext.fetch(descriptor).first
    }

    /// The error's type only: its message can quote a provider's reply.
    private func audit(_ operation: String, error: Error, uncertain: Bool) {
        AppLogger.audit(.runtimeMCPPolicy, category: "Worker", taskID: taskID, fields: [
            "operation": operation,
            "run_id": runID.uuidString,
            "outcome": uncertain ? "uncertain" : "refused",
            "error_type": String(describing: type(of: error))
        ], level: uncertain ? .error : .warning)
    }
}

/// Carries a broker request, which arrives on the broker's connection thread,
/// to the handler on the main actor, and waits for the answer.
///
/// The broker's MCP server answers one line at a time and synchronously, so the
/// wait is a semaphore on that thread — a GCD thread, never one from Swift's
/// cooperative pool and never the main thread, which is the one being waited on.
/// The wait is bounded: a send that outlives it keeps going and records its own
/// outcome, and the agent is told the outcome is not known yet, so it does not
/// ask twice.
final class BrokeredExternalActionBridge: BrokeredExternalActionRequesting, @unchecked Sendable {
    /// Under the CLI relay's 305-second receive timeout, so the agent hears this
    /// answer rather than a dropped connection.
    static let defaultTimeoutSeconds: TimeInterval = 240
    /// Opening a connector is one save, and the read it was asked for still has
    /// to fit inside the caller's own timeout.
    static let grantTimeoutSeconds: TimeInterval = 60

    private let handler: BrokeredExternalActionHandler
    private let timeoutSeconds: TimeInterval

    init(handler: BrokeredExternalActionHandler, timeoutSeconds: TimeInterval = defaultTimeoutSeconds) {
        self.handler = handler
        self.timeoutSeconds = timeoutSeconds
    }

    var mayAllowHeldBackConnectors: Bool { handler.mayAllowHeldBackConnectors }

    /// False when ASTRA does not answer in time: the broker keeps the connector
    /// held back, and asks again on the next call.
    func allowHeldBackConnector(_ withholding: BrokeredConnectorCredentialWithholding) -> Bool {
        answer(within: min(timeoutSeconds, Self.grantTimeoutSeconds)) {
            $0.allowHeldBackConnector(withholding)
        } ?? false
    }

    func sendStagedConnectorMutation(_ request: StagedConnectorMutationRequest) -> BrokeredExternalActionOutcome {
        wait { await $0.sendStagedConnectorMutation(request) }
    }

    func postGitHubReview(_ request: GitHubReviewPostRequest) -> BrokeredExternalActionOutcome {
        wait { await $0.postGitHubReview(request) }
    }

    func makeGitHubChange(_ request: GitHubChangeRequest) -> BrokeredExternalActionOutcome {
        // Unlike a staged proposal, a change leaves nothing behind for the
        // run's end to find, so "the user will be asked" is only said by the
        // handler, once it has recorded the request.
        guard !Thread.isMainThread else {
            return .refused(message: "ASTRA could not take this request, so nothing was changed on GitHub. Ask again.")
        }
        // This thread stops waiting a fixed time from now, however long the
        // call below is queued for the main actor, so the handler counts from
        // here too.
        let askedAt = Date()
        return wait { await $0.makeGitHubChange(request, askedAt: askedAt) }
    }

    private func wait(
        _ work: @escaping @MainActor @Sendable (BrokeredExternalActionHandler) async -> BrokeredExternalActionOutcome
    ) -> BrokeredExternalActionOutcome {
        // Nothing is sent from the main thread, so the proposal stays for the
        // user's review.
        guard !Thread.isMainThread else { return .awaitingReview }
        return answer(within: timeoutSeconds, work) ?? .uncertain(message: """
            ASTRA did not finish within \(Int(timeoutSeconds)) seconds. It keeps going and records \
            what happened in the chat; it may already have happened.
            """)
    }

    /// The handler's answer, or nil when it did not come in time. Also nil on
    /// the main thread without asking: waiting there would wait on itself, and
    /// the broker never calls from it.
    private func answer<Value: Sendable>(
        within seconds: TimeInterval,
        _ work: @escaping @MainActor @Sendable (BrokeredExternalActionHandler) async -> Value
    ) -> Value? {
        guard !Thread.isMainThread else { return nil }
        let answer = BrokeredExternalActionAnswer<Value>()
        let semaphore = DispatchSemaphore(value: 0)
        let handler = handler
        Task { @MainActor in
            answer.set(await work(handler))
            semaphore.signal()
        }
        guard semaphore.wait(timeout: .now() + seconds) == .success else { return nil }
        return answer.value
    }
}

private final class BrokeredExternalActionAnswer<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value?

    var value: Value? {
        lock.withLock { stored }
    }

    func set(_ answer: Value) {
        lock.withLock { stored = answer }
    }
}
