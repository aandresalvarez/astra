import Foundation
import ASTRACore
import ASTRAModels

enum TaskDecisionDockTone: String, Equatable {
    case neutral
    case running
    case attention
    case success
    case failed
    case verified
    case closed
}

enum TaskDecisionDockActionKind: String, Equatable {
    case stop
    case stopRun
    case reviewWorkspaceContinuation
    case cancelTurnRequest
    case allowOnce
    case allowSimilar
    case reviewGitPublish
    case reviewGitHubReview
    case reviewConnectorMutation
    case approveResult
    case dismissReview
    case approveCorrection
    case createCorrectionTask
    case dismissCorrection
    case openPlan
    case runApprovedPlan
    case runTask
    case retry
    case checkTimedOutRun
    case resume
    case reportProblem
    case openArtifact
    case closeTask
    case closeAnyway
    case closeWithoutRunningPlan
    case reopenTask
    case switchRuntime
    /// Run the repair a stopped run asked for (sign in, open a page).
    case runRepair
    /// The two answers to "connect a credential to this project's container?".
    case connectContainerCredential
    case runWithoutContainerCredential
    case reviewProviderReservations
}

enum TaskThreadAffordance: Hashable {
    case artifactOpen
    case runDetails
    case missionControlDetails
    case planDetails
}

struct TaskDecisionDockAction: Equatable, Identifiable {
    var id: String { "\(kind.rawValue):\(payload ?? ""):\(title)" }
    var kind: TaskDecisionDockActionKind
    var title: String
    var systemImage: String
    var payload: String?
    var help: String?
    var isEnabled: Bool = true
    var providerRetryRunID: UUID? = nil
}

struct TaskDecisionDockMetric: Equatable, Identifiable {
    var id: String
    var title: String
    var value: String
    var tone: TaskDecisionDockTone
}

struct TaskDecisionDockDetail: Equatable, Identifiable {
    var id: String
    var title: String
    var summary: String
    var systemImage: String
    var tone: TaskDecisionDockTone
    var isMonospaced: Bool = false
}

struct TaskDecisionDockPresentation: Equatable {
    /// The run a provider reservation blocked. `runtime` is the ready provider
    /// to offer instead, when there is one.
    struct ProviderRecoveryAlternative: Equatable {
        let runtime: AgentRuntimeID?
        let blockedRunID: UUID
    }

    struct Context: Equatable {
        var status: TaskStatus
        var isClosed: Bool
        var review: TaskReviewPresentation
        var mission: MissionControlPresentation?
        var verification: TaskVerificationPresentation?
        var pendingReviewState: PendingTaskReviewState
        var hasRuntimePermissionRequest: Bool
        var runtimePermissionTitle: String?
        var runtimePermissionSummary: String?
        var runtimePermissionScope: String?
        var runtimePermissionCommandPreview: String?
        var runtimePermissionAllowSimilarLabel: String?
        var canApproveSimilarRuntimePermission: Bool
        /// The task runs in Auto: the user opted out of per-action prompts.
        var isAutoPermissionMode: Bool = false
        var runtimePermissionIsConnectorCredential: Bool = false
        /// Nothing is paused: the run is over and the request only asks to unseal
        /// a connector for the next one.
        var runtimePermissionIsOffer: Bool = false
        /// The person does it on the page, and the answer only lets the agent go on.
        var runtimePermissionIsForPerson: Bool = false
        var hasGitPublishRequest: Bool = false
        var githubReviewPath: String?
        /// Destinations of the connector mutations waiting for review, e.g.
        /// `["STAR / Bug"]`. Empty means none pending. Scope only — the ticket
        /// body is in the staged file and is read in the review sheet, not
        /// summarised into a dock row.
        var pendingConnectorMutationTargets: [String] = []
        var hasExecutableApprovedPlan: Bool
        var planActionTitle: String?
        var planActionDetail: String?
        var planModeLabel: String?
        var canOpenPlan: Bool
        var isPlanCanvasVisible: Bool
        var canRunApprovedPlan: Bool
        var latestRunHasNoUsableResult: Bool
        var completedTaskNeedsArtifactAttention: Bool
        var canCancel: Bool
        var canRun: Bool
        var canApprove: Bool
        var canRetry: Bool
        var canResume: Bool
        var hasApprovedPermissionContinuation: Bool = false
        var canReportProblem: Bool = false
        var canToggleDone: Bool
        var hasProviderSession: Bool
        var failureReason: String?
        var launchBlock: TaskRunLaunchBlockPayload?
        /// The repair the latest run stopped for (a plugin sign-in expired).
        var repair: RepairAction?
        /// The latest run stopped to ask before connecting a credential to the
        /// project's container, and nobody has answered.
        var containerCredentialQuestion: ContainerCredentialQuestion? = nil
        var artifactPaths: [String]
        var extraDetails: [TaskDecisionDockDetail] = []
        var visibleThreadAffordances: Set<TaskThreadAffordance> = []
        var recoveryBlockMessage: String? = nil
        var timeoutRecoveryRunID: UUID? = nil
        var providerRecoveryAlternative: ProviderRecoveryAlternative? = nil

        /// Auto allows a connector's credentials for the task without asking, so
        /// a credential card reaches an Auto task only when that grant could not
        /// be applied or the request predates the switch to Auto. There the most
        /// the card can do is not repeat itself. "Allow once" lives only in the
        /// run it resumes, so it asks again on every turn and every Retry; the
        /// task-scoped approval leads instead. Without one there is nothing
        /// to lead with. An offer leads with it in every mode, because "Allow once"
        /// has no run to resume there: it approved the task and granted nothing.
        var prefersTaskScopedRuntimePermission: Bool {
            (isAutoPermissionMode || runtimePermissionIsOffer)
                && runtimePermissionIsConnectorCredential
                && canApproveSimilarRuntimePermission
        }
    }

    static let taskScopedPermissionScope = "Scope: this task. Allow once covers only this run."
    static let offeredConnectorPermissionScope = "Scope: this task, from the next run on."

    var id: String
    var icon: String
    var tone: TaskDecisionDockTone
    var title: String
    var summary: String
    /// Short dot-separated evidence ("3 artifacts · 2 files changed ·
    /// syntax checked") rendered inline after the title in the compact row.
    /// `summary` stays hover/accessibility copy per the decision-dock spec.
    var compactMeta: String? = nil
    var metrics: [TaskDecisionDockMetric]
    var details: [TaskDecisionDockDetail]
    var primaryAction: TaskDecisionDockAction?
    var secondaryActions: [TaskDecisionDockAction]
    var overflowActions: [TaskDecisionDockAction]
    var prefersExpandedDetails: Bool

    var hasDetails: Bool { !details.isEmpty }
    var hasActions: Bool { primaryAction != nil || !secondaryActions.isEmpty || !overflowActions.isEmpty }
    var utilityActions: [TaskDecisionDockAction] {
        flattenedSupportActions.filter(\.kind.isDecisionDockUtility)
    }
    var showsDetailsToggle: Bool { hasDetails }
    /// The "…" menu of the task has Close or Reopen only where this is false.
    var closesOrReopensTask: Bool {
        ([primaryAction].compactMap { $0 } + flattenedSupportActions).contains { $0.kind.closesOrReopensTask }
    }
    var secondaryDecisionActions: [TaskDecisionDockAction] {
        flattenedSupportActions.filter { !$0.kind.isDecisionDockUtility }
    }
    var usesOverflowMenu: Bool { false }

    private var flattenedSupportActions: [TaskDecisionDockAction] {
        var seen = Set<String>()
        var result: [TaskDecisionDockAction] = []
        for action in secondaryActions + overflowActions {
            guard seen.insert(action.id).inserted else { continue }
            result.append(action)
        }
        return result
    }

    static func build(_ context: Context) -> TaskDecisionDockPresentation? {
        guard var presentation = dock(context) else { return nil }
        if presentation.primaryAction?.kind != .reviewProviderReservations,
           let review = providerReservationReviewAction(context, title: "Review earlier run") {
            presentation.secondaryActions.append(review)
        }
        return presentation
    }

    private static func dock(_ context: Context) -> TaskDecisionDockPresentation? {
        if context.isClosed {
            return closedPresentation(context)
        }

        if let message = context.recoveryBlockMessage {
            // A reservation block is a warning the person can act on: the
            // primary action shows what is known and what continuing does.
            let review = context.timeoutRecoveryRunID == nil ? providerReservationReviewAction(context, title: "Continue…") : nil
            return TaskDecisionDockPresentation(
                id: "recovery-blocked", icon: review == nil ? "lock.fill" : "exclamationmark.triangle.fill", tone: .attention,
                title: review == nil ? "Recovery blocked" : "Earlier run may be active", summary: message,
                metrics: metrics(context), details: details(context),
                primaryAction: context.canRetry ? (context.timeoutRecoveryRunID.map(checkTimedOutRun)
                    ?? review ?? action(.retry, title: "Check again", systemImage: "arrow.clockwise")) : nil,
                secondaryActions: [providerRecoverySwitchAction(context)].compactMap { $0 },
                overflowActions: closeOverflowActions(context, closeTitle: nil),
                prefersExpandedDetails: false
            )
        }

        if context.hasRuntimePermissionRequest {
            return runtimePermissionPresentation(context)
        }

        // Asked at every permission level: it decides whether a project's
        // code may hold a credential, not what the agent does.
        if context.status == .pendingUser, let question = context.containerCredentialQuestion {
            return containerCredentialPresentation(context, question: question)
        }

        if context.hasGitPublishRequest {
            return gitPublishPresentation(context)
        }

        if context.githubReviewPath != nil {
            return gitHubReviewPresentation(context)
        }

        // After publication, before the advisory surfaces. A staged mutation
        // blocks nothing — the run is over and the agent is not waiting — but it
        // is the only row here that puts something into a system outside ASTRA,
        // so it outranks anything the user can act on later without consequence.
        if !context.pendingConnectorMutationTargets.isEmpty {
            return connectorMutationPresentation(context)
        }

        if context.status == .cancelled,
           let stopping = context.extraDetails.first(where: { $0.id == "runtime-unlaunched-stopping" }) {
            return TaskDecisionDockPresentation(id: "unlaunched-stopping", icon: stopping.systemImage, tone: .attention,
                title: stopping.title, summary: stopping.summary,
                metrics: metrics(context), details: details(context), primaryAction: nil,
                secondaryActions: [], overflowActions: [], prefersExpandedDetails: false)
        }

        if let correction = context.mission?.correction {
            return correctionPresentation(context, correction: correction)
        }

        if context.hasExecutableApprovedPlan {
            return planPresentation(context)
        }

        if [.cancelled, .failed, .pendingUser].contains(context.status),
           let terminal = context.extraDetails.first(where: { $0.id == "runtime-unlaunched-terminal" }) {
            return TaskDecisionDockPresentation(id: "unlaunched", icon: terminal.systemImage, tone: .attention,
                title: terminal.title, summary: terminal.summary, compactMeta: "Provider never started",
                metrics: metrics(context), details: details(context), primaryAction: nil,
                secondaryActions: [providerRecoverySwitchAction(context), firstArtifactAction(context)].compactMap { $0 },
                overflowActions: supportAndCloseOverflowActions(context, closeTitle: nil), prefersExpandedDetails: false)
        }

        switch context.status {
        case .running:
            guard context.canCancel else { return passivePresentation(context, title: context.extraDetails.first { $0.id == "runtime-preparation" }?.title ?? "Task running") }
            return runningPresentation(context)
        case .pendingUser:
            guard !context.pendingReviewState.isDismissed || context.pendingReviewState.dismissalReason != nil else {
                return passivePresentation(context, title: "Review dismissed")
            }
            return pendingReviewPresentation(context)
        case .queued:
            return queuedPresentation(context)
        case .failed, .budgetExceeded:
            return failedPresentation(context)
        case .completed:
            if context.completedTaskNeedsArtifactAttention || context.latestRunHasNoUsableResult {
                return noUsableResultPresentation(context)
            }
            return completedPresentation(context)
        case .cancelled:
            return cancelledPresentation(context)
        case .draft:
            return context.mission == nil && context.verification == nil && context.extraDetails.isEmpty
                ? nil
                : passivePresentation(context, title: "Draft")
        }
    }

    private static func runningPresentation(_ context: Context) -> TaskDecisionDockPresentation {
        return TaskDecisionDockPresentation(
            id: "running",
            icon: "stop.circle.fill",
            tone: .running,
            title: context.extraDetails.first { $0.id == "runtime-preparation" }?.title ?? "Task running",
            summary: firstNonEmpty(context.extraDetails.first?.summary, "The agent is working. Stop it here if you need to change direction."),
            metrics: metrics(context),
            details: details(context),
            primaryAction: action(.stop, title: "Stop", systemImage: "stop.fill"),
            secondaryActions: [],
            overflowActions: [],
            prefersExpandedDetails: context.extraDetails.contains { $0.tone == .attention || $0.tone == .failed }
        )
    }

    private static func runtimePermissionPresentation(_ context: Context) -> TaskDecisionDockPresentation {
        let leadsWithTaskScope = context.prefersTaskScopedRuntimePermission
        var dockDetails = details(context)
        appendIfPresent(
            TaskDecisionDockDetail(
                id: "permission.scope",
                title: "Permission scope",
                summary: leadsWithTaskScope
                    ? (context.runtimePermissionIsOffer ? offeredConnectorPermissionScope : taskScopedPermissionScope)
                    : (context.runtimePermissionScope ?? ""),
                systemImage: "scope",
                tone: .attention
            ),
            to: &dockDetails
        )
        appendIfPresent(
            TaskDecisionDockDetail(
                id: "permission.command",
                title: "Command",
                summary: context.runtimePermissionCommandPreview ?? "",
                systemImage: "terminal",
                tone: .attention,
                isMonospaced: true
            ),
            to: &dockDetails
        )
        let approvals = runtimePermissionApprovalActions(context)

        return TaskDecisionDockPresentation(
            id: "runtime-permission",
            icon: "hand.raised.fill",
            tone: .attention,
            title: context.runtimePermissionTitle ?? "Permission needed",
            summary: context.runtimePermissionSummary ?? "The provider needs one-time permission before it can continue.",
            metrics: metrics(context),
            details: dockDetails,
            primaryAction: approvals.primary,
            secondaryActions: [
                context.canRetry ? action(.retry, title: "Retry", systemImage: "arrow.clockwise") : nil,
                approvals.alternative
            ].compactMap { $0 },
            overflowActions: closeOverflowActions(context, closeTitle: nil),
            prefersExpandedDetails: true
        )
    }

    /// The two ways to answer a runtime-permission request, in the order the
    /// dock shows them. Ordinarily the one-run approval leads. When the task
    /// prefers task scope, the approval that outlives the run leads instead, and
    /// its title names the scope because the click now reaches past the run it
    /// resumes; the tooltip keeps the request's own wording ("Allow these
    /// connectors for task").
    private static func runtimePermissionApprovalActions(
        _ context: Context
    ) -> (primary: TaskDecisionDockAction?, alternative: TaskDecisionDockAction?) {
        if context.prefersTaskScopedRuntimePermission {
            let allowForTask = action(
                .allowSimilar,
                title: context.runtimePermissionIsOffer ? "Allow for this task" : "Allow for task & continue",
                systemImage: "lock.open.fill",
                help: context.runtimePermissionAllowSimilarLabel ?? "Allow for the rest of this task."
            )
            let allowOnce = context.canApprove && !context.runtimePermissionIsOffer
                ? action(
                    .allowOnce,
                    title: "Allow once & continue",
                    systemImage: "lock.open",
                    help: "Allow only this run. The next message or Retry asks again."
                )
                : nil
            return (allowForTask, allowOnce)
        }
        let allowOnce = context.canApprove && !context.runtimePermissionIsOffer
            ? context.runtimePermissionIsForPerson
                ? action(.allowOnce, title: "Continue", systemImage: "arrow.right")
                : action(.allowOnce, title: "Allow once & continue", systemImage: "lock.open.fill")
            : nil
        let allowSimilar = context.canApproveSimilarRuntimePermission
            ? action(
                .allowSimilar,
                title: "Allow similar",
                systemImage: "checkmark.shield",
                help: context.runtimePermissionAllowSimilarLabel ?? "Allow similar requests for this task."
            )
            : nil
        return (allowOnce, allowSimilar)
    }

    /// The row carries the question and its two answers. What connecting means
    /// is in the conversation, where the run that asked says it in full.
    private static func containerCredentialPresentation(
        _ context: Context, question: ContainerCredentialQuestion
    ) -> TaskDecisionDockPresentation {
        TaskDecisionDockPresentation(
            id: "container-credential-question",
            icon: "key.fill",
            tone: .attention,
            title: ContainerCredentialQuestion.title,
            summary: question.summary,
            metrics: metrics(context),
            details: details(context, additional: [TaskDecisionDockDetail(
                id: "container-credential", title: "What connecting means", summary: question.summary,
                systemImage: "key", tone: .attention
            )]),
            primaryAction: context.canRetry ? action(
                .connectContainerCredential, title: "Connect", systemImage: "key.fill",
                help: "Connect the credential and remember that for this project."
            ) : nil,
            secondaryActions: context.canRetry ? [action(
                .runWithoutContainerCredential, title: "Not now", systemImage: "arrow.right.circle",
                help: "Run this task without the credential. A new task asks again."
            )] : [],
            overflowActions: closeOverflowActions(context, closeTitle: nil),
            prefersExpandedDetails: true
        )
    }

    private static func gitPublishPresentation(_ context: Context) -> TaskDecisionDockPresentation {
        TaskDecisionDockPresentation(
            id: "git-publish-approval",
            icon: "arrow.triangle.branch",
            tone: .attention,
            title: "Publication approval needed",
            summary: "Review the exact branch, files, commit, and draft pull request before ASTRA publishes it.",
            metrics: metrics(context),
            details: details(context),
            primaryAction: action(
                .reviewGitPublish,
                title: "Review & publish",
                systemImage: "arrow.up.doc.fill"
            ),
            secondaryActions: [
                context.canRetry ? action(.retry, title: "Retry agent", systemImage: "arrow.clockwise") : nil,
                firstArtifactAction(context)
            ].compactMap { $0 },
            overflowActions: supportAndCloseOverflowActions(context, closeTitle: nil),
            prefersExpandedDetails: true
        )
    }

    private static func gitHubReviewPresentation(_ context: Context) -> TaskDecisionDockPresentation {
        TaskDecisionDockPresentation(
            id: "github-review-approval",
            icon: "text.bubble.fill",
            tone: .attention,
            title: "GitHub review ready to post",
            summary: "Review the summary and inline comments before ASTRA posts them to the pull request.",
            metrics: metrics(context),
            details: details(context),
            primaryAction: action(.reviewGitHubReview, title: "Review comments", systemImage: "text.bubble"),
            secondaryActions: [
                context.canRetry ? action(.retry, title: "Retry agent", systemImage: "arrow.clockwise") : nil,
                firstArtifactAction(context)
            ].compactMap { $0 },
            overflowActions: supportAndCloseOverflowActions(context, closeTitle: nil),
            prefersExpandedDetails: true
        )
    }

    private static func connectorMutationPresentation(_ context: Context) -> TaskDecisionDockPresentation {
        let targets = context.pendingConnectorMutationTargets
        let title = targets.count == 1
            ? "Send approval needed"
            : "\(targets.count) sends need approval"
        let scopeDetail = TaskDecisionDockDetail(
            id: "connector-mutation.targets",
            title: targets.count == 1 ? "Destination" : "Destinations",
            summary: targets.joined(separator: " · "),
            systemImage: "paperplane",
            tone: .attention
        )
        return TaskDecisionDockPresentation(
            id: "connector-mutation-approval",
            icon: "paperplane.fill",
            tone: .attention,
            title: title,
            // Says who sends and with what, because the agent could not: the
            // credential is in the Keychain and was never projected to it.
            summary: "The agent composed this but could not send it. "
                + "Review the exact payload before ASTRA sends it with the connector's credential.",
            metrics: metrics(context),
            details: details(context, additional: [scopeDetail]),
            primaryAction: action(
                .reviewConnectorMutation,
                title: "Review & send",
                systemImage: "paperplane.fill"
            ),
            secondaryActions: [firstArtifactAction(context)].compactMap { $0 },
            overflowActions: supportAndCloseOverflowActions(context, closeTitle: nil),
            prefersExpandedDetails: true
        )
    }

    private static func correctionPresentation(
        _ context: Context,
        correction: MissionControlCorrection
    ) -> TaskDecisionDockPresentation {
        let correctionDetail = TaskDecisionDockDetail(
            id: "correction",
            title: "Fix",
            summary: "\(correction.failedAssertionID): \(correction.suggestedRepair)",
            systemImage: "wrench.and.screwdriver",
            tone: .failed
        )
        return TaskDecisionDockPresentation(
            id: "correction-\(correction.correctiveStepID)",
            icon: "wrench.and.screwdriver.fill",
            tone: .failed,
            title: "Correction needed",
            summary: "Fix \(correction.failedAssertionID), then rerun validation.",
            metrics: metrics(context),
            details: details(context, additional: [correctionDetail]),
            primaryAction: action(
                .approveCorrection,
                title: correction.status == "approved" ? "Approved" : "Approve",
                systemImage: "checkmark",
                payload: correction.correctiveStepID,
                isEnabled: correction.status != "approved"
            ),
            secondaryActions: [
                providerRecoverySwitchAction(context),
                firstArtifactAction(context),
                action(.createCorrectionTask, title: "Create task", systemImage: "plus.square", payload: correction.correctiveStepID)
            ].compactMap { $0 },
            overflowActions: [
                action(.dismissCorrection, title: "Dismiss", systemImage: "xmark", payload: correction.correctiveStepID)
            ] + closeOverflowActions(context, closeTitle: nil),
            prefersExpandedDetails: true
        )
    }

    private static func planPresentation(_ context: Context) -> TaskDecisionDockPresentation {
        let title = context.planActionTitle ?? "Approve next step"
        return TaskDecisionDockPresentation(
            id: "approved-plan",
            icon: title == "Run remaining plan" ? "play.circle.fill" : "checkmark.circle.fill",
            tone: title == "Run remaining plan" ? .attention : .verified,
            title: title,
            summary: context.planActionDetail ?? "Review the next approved plan step, then continue.",
            metrics: metrics(context),
            details: details(context, additional: [
                context.planModeLabel.map {
                    TaskDecisionDockDetail(
                        id: "plan.mode",
                        title: "Execution mode",
                        summary: $0,
                        systemImage: "slider.horizontal.3",
                        tone: .neutral
                    )
                }
            ].compactMap { $0 }),
            primaryAction: action(
                .runApprovedPlan,
                title: title,
                systemImage: title == "Run remaining plan" ? "play.fill" : "checkmark",
                isEnabled: context.canRunApprovedPlan
            ),
            secondaryActions: [
                providerRecoverySwitchAction(context),
                context.canOpenPlan
                    ? action(
                        .openPlan,
                        title: context.isPlanCanvasVisible ? "Hide Plan" : "Open Plan",
                        systemImage: "list.bullet.clipboard"
                    )
                    : nil
            ].compactMap { $0 },
            overflowActions: closeOverflowActions(context, closeTitle: TaskPresentationState.closeWithoutRunningPlanActionTitle),
            prefersExpandedDetails: false
        )
    }

    private static func pendingReviewPresentation(_ context: Context) -> TaskDecisionDockPresentation {
        let dismissalReason = context.pendingReviewState.dismissalReason
        let isBlocked = dismissalReason == .policyBlocked
        let isMissingArtifact = dismissalReason == .noUsableResult || dismissalReason == .missingRequiredArtifact
        let couldNotBeChecked = context.verification?.didNotRun == true
        let title = isMissingArtifact
            ? "No usable result"
            : (isBlocked ? (context.launchBlock?.title ?? "Policy blocked")
                : (couldNotBeChecked ? TaskPresentationState.notCheckedRunLabel : "Needs your review"))
        let summary: String
        if isBlocked {
            summary = context.launchBlock?.remediation.map { "The run stopped before completion. \($0) Dismissing will not mark it completed." }
                ?? "The run stopped before completion. Retry with broader policy permissions; dismissing will not mark it completed."
        } else if isMissingArtifact {
            summary = "The task did not create the expected artifact. Retry or dismiss without marking it completed."
        } else if couldNotBeChecked {
            summary = "A required check did not run. Review the result yourself and approve it, or retry to run the check again."
        } else {
            summary = "Review the latest output, then approve it or retry the task."
        }

        return TaskDecisionDockPresentation(
            id: "pending-review-\(dismissalReason.map(String.init(describing:)) ?? "normal")",
            icon: isBlocked ? "shield.slash.fill" : (isMissingArtifact ? "doc.questionmark" : "person.crop.circle.badge.questionmark"),
            tone: isBlocked || isMissingArtifact ? .failed : .attention,
            title: title,
            summary: summary,
            metrics: metrics(context),
            details: details(context),
            primaryAction: context.canApprove
                ? action(
                    dismissalReason == nil ? .approveResult : .dismissReview,
                    title: dismissalReason == nil ? "Approve result" : "Dismiss",
                    systemImage: "checkmark"
                )
                : nil,
            secondaryActions: [
                providerRecoverySwitchAction(context) ?? (isBlocked ? suggestedRuntimeSwitchAction(context) : nil),
                context.canRetry ? action(.retry, title: "Retry", systemImage: "arrow.clockwise") : nil,
                firstArtifactAction(context)
            ].compactMap { $0 },
            overflowActions: supportAndCloseOverflowActions(
                context,
                closeTitle: isMissingArtifact ? TaskPresentationState.closeAnywayActionTitle : nil
            ),
            prefersExpandedDetails: isBlocked || isMissingArtifact
        )
    }

    private static func providerRecoverySwitchAction(_ context: Context) -> TaskDecisionDockAction? {
        guard context.status == .pendingUser || context.status == .failed else { return nil }
        return runtimeSwitchAction(context.providerRecoveryAlternative?.runtime, canRetry: context.canRetry,
            blockedRunID: context.providerRecoveryAlternative?.blockedRunID)
    }

    /// Offered wherever a reservation blocked the latest run, whatever status a
    /// cancelled retry left behind. Inspecting is read-only; nothing is set
    /// aside until the person reads the warning and continues.
    private static func providerReservationReviewAction(_ context: Context, title: String) -> TaskDecisionDockAction? {
        guard !context.isClosed, context.canRetry, context.providerRecoveryAlternative != nil else { return nil }
        return action(.reviewProviderReservations, title: title, systemImage: "arrow.right.circle",
            help: "See what is known about the earlier run holding this provider's settings, then choose whether to continue.")
    }

    private static func suggestedRuntimeSwitchAction(_ context: Context) -> TaskDecisionDockAction? {
        // Gated on canRetry like the adjacent .retry action — without a
        // handler to actually run the switched task, offering this button
        // would silently no-op when tapped.
        runtimeSwitchAction(context.launchBlock?.suggestedRuntimeID.flatMap(AgentRuntimeID.init(rawValue:)), canRetry: context.canRetry)
    }

    private static func runtimeSwitchAction(_ runtime: AgentRuntimeID?, canRetry: Bool, blockedRunID: UUID? = nil) -> TaskDecisionDockAction? {
        guard canRetry, let runtime else { return nil }
        var result = action(
            .switchRuntime,
            title: "Switch to \(runtime.displayName)",
            systemImage: "arrow.triangle.2.circlepath",
            payload: runtime.rawValue,
            help: "Switch this task to \(runtime.displayName) and retry."
        )
        result.providerRetryRunID = blockedRunID
        return result
    }

    private static func queuedPresentation(_ context: Context) -> TaskDecisionDockPresentation {
        TaskDecisionDockPresentation(
            id: "queued",
            icon: "play.circle.fill",
            tone: .running,
            title: "Ready to run",
            summary: "Start this task now, or send a message below to refine it first.",
            metrics: metrics(context),
            details: details(context),
            primaryAction: context.canRun ? action(.runTask, title: "Run task", systemImage: "play.fill") : nil,
            secondaryActions: [],
            overflowActions: closeOverflowActions(context, closeTitle: nil),
            prefersExpandedDetails: false
        )
    }

    /// Whether it says only that the last run failed. A question, a review or a
    /// budget comes before that, and nothing else may take its place.
    var isAboutFailedRun: Bool { id == Self.failedID || id == Self.repairID }
    private static let failedID = "failed"
    private static let repairID = "repair-required"

    /// The run stopped because a plugin needs the person (a CLI sign-in
    /// expired). The repair leads; Resume picks the same session back up.
    private static func repairPresentation(_ context: Context, repair: RepairAction) -> TaskDecisionDockPresentation {
        let canResume = context.canResume && context.hasProviderSession
        return TaskDecisionDockPresentation(
            id: repairID,
            icon: "key.fill",
            tone: .attention,
            title: repair.title,
            summary: repair.detail,
            metrics: metrics(context),
            details: details(context),
            primaryAction: action(.runRepair, title: repair.verb, systemImage: "key.fill"),
            secondaryActions: [
                canResume ? action(.resume, title: "Resume", systemImage: "play.fill") : nil,
                context.canRetry ? action(.retry, title: "Retry", systemImage: "arrow.clockwise") : nil,
                context.canReportProblem
                    ? action(.reportProblem, title: "Report a Problem", systemImage: "exclamationmark.bubble")
                    : nil
            ].compactMap { $0 },
            overflowActions: supportAndCloseOverflowActions(context, closeTitle: nil),
            prefersExpandedDetails: false
        )
    }

    private static func failedPresentation(_ context: Context) -> TaskDecisionDockPresentation {
        if context.status == .failed, let repair = context.repair {
            return repairPresentation(context, repair: repair)
        }
        let overBudget = context.status == .budgetExceeded
        return TaskDecisionDockPresentation(
            id: overBudget ? "budget-exceeded" : failedID,
            icon: overBudget ? "speedometer" : "exclamationmark.triangle.fill",
            tone: .failed,
            title: overBudget ? "Budget exceeded" : "Run stopped",
            summary: overBudget
                ? TaskRequestBudget.exhaustedMessage
                : (context.failureReason ?? "The run failed. Review the output, then resume or retry."),
            metrics: metrics(context),
            details: details(context, additional: overBudget ? [] : [failureReasonDetail(context)].compactMap { $0 }),
            primaryAction: context.canResume && context.hasProviderSession
                ? action(.resume, title: "Resume", systemImage: "play.fill")
                : (context.canRetry ? action(.retry, title: "Retry", systemImage: "arrow.clockwise") : nil),
            secondaryActions: [
                providerRecoverySwitchAction(context),
                context.canResume && context.hasProviderSession && context.canRetry
                    ? action(.retry, title: "Retry", systemImage: "arrow.clockwise")
                    : nil,
                context.canReportProblem
                    ? action(.reportProblem, title: "Report a Problem", systemImage: "exclamationmark.bubble")
                    : nil,
                firstArtifactAction(context)
            ].compactMap { $0 },
            overflowActions: supportAndCloseOverflowActions(context, closeTitle: nil),
            prefersExpandedDetails: true
        )
    }

    /// The dock's own row shows only the title, so the reason the run stopped
    /// must be a row of its own in the details, not just the row's tooltip.
    private static func failureReasonDetail(_ context: Context) -> TaskDecisionDockDetail? {
        guard let reason = context.failureReason?.trimmingCharacters(in: .whitespacesAndNewlines), !reason.isEmpty,
              reason != TaskFailureReasonPresentation.unknownReason else { return nil }
        return TaskDecisionDockDetail(id: "failure-reason", title: "Why it stopped", summary: reason,
            systemImage: "exclamationmark.bubble", tone: .failed)
    }

    private static func noUsableResultPresentation(_ context: Context) -> TaskDecisionDockPresentation {
        TaskDecisionDockPresentation(
            id: "completed-no-usable-result",
            icon: "doc.questionmark",
            tone: .attention,
            title: "No usable result",
            summary: "Expected artifact was not created.",
            metrics: metrics(context),
            details: details(context),
            primaryAction: context.canRetry ? action(.retry, title: "Retry", systemImage: "arrow.clockwise") : nil,
            secondaryActions: [
                context.hasApprovedPermissionContinuation && context.canResume
                    ? action(.resume, title: "Continue approved request", systemImage: "play.fill") : nil,
                firstArtifactAction(context)
            ].compactMap { $0 },
            overflowActions: supportAndCloseOverflowActions(
                context,
                closeTitle: TaskPresentationState.closeAnywayActionTitle
            ),
            prefersExpandedDetails: true
        )
    }

    private static func completedPresentation(_ context: Context) -> TaskDecisionDockPresentation {
        let verification = context.verification
        let title: String
        let icon: String
        let tone: TaskDecisionDockTone
        if verification?.tone == .verified {
            title = "Result verified"
            icon = verification?.systemImage ?? "checkmark.seal.fill"
            tone = .verified
        } else if verification?.tone == .failed {
            title = "Verification failed"
            icon = verification?.systemImage ?? "exclamationmark.triangle.fill"
            tone = .failed
        } else {
            title = "Result ready"
            icon = "checkmark.circle.fill"
            tone = .success
        }

        return TaskDecisionDockPresentation(
            id: "completed",
            icon: icon,
            tone: tone,
            title: title,
            summary: "Review the result before closing.",
            compactMeta: compactEvidenceMeta(context),
            metrics: metrics(context),
            details: details(context),
            primaryAction: closeOverflowActions(context, closeTitle: nil).first,
            secondaryActions: [
                context.hasApprovedPermissionContinuation && context.canResume
                    ? action(.resume, title: "Continue approved request", systemImage: "play.fill") : nil,
                firstArtifactAction(context)
            ].compactMap { $0 },
            overflowActions: [],
            prefersExpandedDetails: verification?.tone == .failed
        )
    }

    private static func cancelledPresentation(_ context: Context) -> TaskDecisionDockPresentation {
        TaskDecisionDockPresentation(
            id: "cancelled",
            icon: "xmark.circle.fill",
            tone: .attention,
            title: "Run cancelled",
            summary: "Review the partial result, then retry or close.",
            compactMeta: compactEvidenceMeta(context, prefix: "Partial result"),
            metrics: metrics(context),
            details: details(context),
            primaryAction: context.canRetry ? action(.retry, title: "Retry", systemImage: "arrow.clockwise") : nil,
            secondaryActions: [
                firstArtifactAction(context)
            ].compactMap { $0 },
            overflowActions: supportAndCloseOverflowActions(context, closeTitle: nil),
            prefersExpandedDetails: false
        )
    }

    private static func closedPresentation(_ context: Context) -> TaskDecisionDockPresentation {
        TaskDecisionDockPresentation(
            id: "closed",
            icon: "checkmark.circle.fill",
            tone: .closed,
            title: "Task closed",
            summary: "Reopen it if you need to continue with this task.",
            metrics: metrics(context),
            details: details(context),
            primaryAction: closeOverflowActions(context, closeTitle: nil).first,
            secondaryActions: [
                firstArtifactAction(context)
            ].compactMap { $0 },
            overflowActions: [],
            prefersExpandedDetails: false
        )
    }

    private static func passivePresentation(_ context: Context, title: String) -> TaskDecisionDockPresentation? {
        let dockDetails = details(context)
        guard context.mission != nil || context.verification != nil || !dockDetails.isEmpty else { return nil }
        return TaskDecisionDockPresentation(
            id: "passive-\(context.status.rawValue)",
            icon: context.verification?.systemImage ?? "info.circle",
            tone: context.verification.map(tone(from:)) ?? .neutral,
            title: title,
            summary: context.verification?.detail ?? context.mission?.latestHandoffSummary ?? context.review.decisionDetail,
            metrics: metrics(context),
            details: dockDetails,
            primaryAction: nil,
            secondaryActions: [
                firstArtifactAction(context)
            ].compactMap { $0 },
            overflowActions: supportAndCloseOverflowActions(context, closeTitle: nil),
            prefersExpandedDetails: false
        )
    }

    private static func metrics(_ _: Context) -> [TaskDecisionDockMetric] {
        []
    }

    private static func details(
        _ context: Context,
        additional: [TaskDecisionDockDetail] = []
    ) -> [TaskDecisionDockDetail] {
        var output = context.extraDetails

        if let mission = context.mission {
            appendIfPresent(TaskDecisionDockDetail(
                id: "goal",
                title: "Goal",
                summary: mission.objective,
                systemImage: "scope",
                tone: .neutral
            ), to: &output)

            if let activeStep = mission.activeStepTitle {
                appendIfPresent(TaskDecisionDockDetail(
                    id: "active-step",
                    title: "Active step",
                    summary: activeStep,
                    systemImage: "list.bullet.rectangle",
                    tone: .neutral
                ), to: &output)
            }

            appendIfPresent(TaskDecisionDockDetail(
                id: "proof",
                title: "Proof",
                summary: proofSummary(context),
                systemImage: proofIcon(context),
                tone: proofTone(context)
            ), to: &output)
        } else if context.verification != nil || !context.artifactPaths.isEmpty {
            appendIfPresent(TaskDecisionDockDetail(
                id: "proof",
                title: "Proof",
                summary: proofSummary(context),
                systemImage: proofIcon(context),
                tone: proofTone(context)
            ), to: &output)
        }

        appendIfPresent(TaskDecisionDockDetail(
            id: "run",
            title: "Run",
            summary: runSummary(context),
            systemImage: taskStatusIcon(for: context.status, isClosed: context.isClosed),
            tone: taskStatusTone(context)
        ), to: &output)

        for detail in additional {
            appendIfPresent(detail, to: &output)
        }

        return dedupedDetails(output)
    }

    private static func verificationSummary(_ verification: TaskVerificationPresentation) -> String {
        let summary = verification.detail ?? verification.summary
        let cleanedParts = summary
            .components(separatedBy: " · ")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && $0 != "Artifacts: none recorded" }
        return cleanedParts.isEmpty ? verification.summary : cleanedParts.joined(separator: " · ")
    }

    private static func compactEvidenceMeta(
        _ context: Context,
        prefix: String? = nil
    ) -> String? {
        var parts: [String] = []
        if let prefix {
            parts.append(prefix)
        }
        parts.append(contentsOf: compactEvidenceParts(context))
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private static func compactEvidenceParts(_ context: Context) -> [String] {
        var parts: [String] = []
        let artifacts = artifactCount(context)
        if artifacts > 0 {
            parts.append("\(artifacts) \(artifacts == 1 ? "artifact" : "artifacts")")
        }
        if let changedFiles = context.mission?.changedFileCount, changedFiles > 0 {
            parts.append("\(changedFiles) \(changedFiles == 1 ? "file changed" : "files changed")")
        }
        appendIfPresent(compactProofStatus(context), to: &parts)
        return parts
    }

    private static func compactProofStatus(_ context: Context) -> String {
        if let verification = context.verification {
            switch verification.tone {
            case .verified:
                return verificationMentionsSyntax(verification) ? "syntax checked" : "verified"
            case .failed:
                return "verification failed"
            case .attention, .neutral:
                return "not verified"
            }
        }

        guard let mission = context.mission else { return "" }
        let validation = mission.validationSummary.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !validation.isEmpty, validation != "No validation contract" else {
            return "not verified"
        }

        switch mission.tone {
        case .verified:
            return "verified"
        case .failed:
            return "verification failed"
        case .attention, .neutral, .running:
            return humanizedValidationSummary(validation)
        }
    }

    private static func proofSummary(_ context: Context) -> String {
        let artifactSentence = artifactEvidenceSentence(context)
        if let verification = context.verification {
            switch verification.tone {
            case .verified:
                if verificationMentionsSyntax(verification) {
                    let artifacts = artifactCount(context)
                    if artifacts > 0 {
                        return "Syntax checked for \(artifacts) \(artifacts == 1 ? "artifact" : "artifacts")."
                    }
                }
                return firstNonEmpty(verifiedProofSummary(artifactSentence), verificationSummary(verification))
            case .attention, .neutral:
                // A test command that could not run says why, also without a plan.
                if !verification.didNotRun, context.mission?.validationSummary == "No validation contract" {
                    return firstNonEmpty(
                        ["No validation contract.", artifactSentence].compactMap { $0 }.joined(separator: " "),
                        "No validation contract."
                    )
                }
                return verificationSummary(verification)
            case .failed:
                return verificationSummary(verification)
            }
        }

        if let mission = context.mission {
            let validation = mission.validationSummary.trimmingCharacters(in: .whitespacesAndNewlines)
            if validation.isEmpty || validation == "No validation contract" {
                return firstNonEmpty(
                    ["No validation contract.", artifactSentence].compactMap { $0 }.joined(separator: " "),
                    "No validation contract."
                )
            }
            if mission.tone == .verified {
                return firstNonEmpty(verifiedProofSummary(artifactSentence), humanizedValidationSummary(validation))
            }
            return humanizedValidationSummary(validation)
        }

        return artifactSentence ?? "No structured proof is recorded yet."
    }

    private static func proofIcon(_ context: Context) -> String {
        if let verification = context.verification {
            return verification.systemImage
        }
        return context.mission?.tone == .verified ? "checkmark.seal.fill" : "checklist.checked"
    }

    private static func proofTone(_ context: Context) -> TaskDecisionDockTone {
        if let verification = context.verification {
            return tone(from: verification)
        }
        if let mission = context.mission {
            return tone(from: mission.tone)
        }
        return artifactCount(context) > 0 ? .attention : .neutral
    }

    private static func runSummary(_ context: Context) -> String {
        var parts = [taskStatusSummary(context)]
        if let mission = context.mission {
            let missionStatus = "\(mission.statusTitle): \(mission.statusSummary)"
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !missionStatus.isEmpty, missionStatus != parts[0] {
                parts.append(missionStatus)
            }
            appendIfPresent(mission.nextAction, to: &parts)
        }
        return parts.joined(separator: ". ")
    }

    private static func artifactCount(_ context: Context) -> Int {
        max(context.mission?.artifactCount ?? 0, context.artifactPaths.count)
    }

    private static func artifactEvidenceSentence(_ context: Context) -> String? {
        let count = artifactCount(context)
        guard count > 0 else { return nil }
        return "ASTRA found \(count) \(count == 1 ? "artifact" : "artifacts")."
    }

    private static func verifiedProofSummary(_ artifactSentence: String?) -> String {
        if let artifactSentence {
            return "Verified. \(artifactSentence)"
        }
        return "Verified."
    }

    private static func verificationMentionsSyntax(_ verification: TaskVerificationPresentation) -> Bool {
        let text = [verification.title, verification.summary, verification.detail]
            .compactMap { $0 }
            .joined(separator: " ")
            .lowercased()
        return text.contains("syntax")
    }

    private static func humanizedValidationSummary(_ summary: String) -> String {
        let lowercased = summary.lowercased()
        if lowercased.contains("passed") {
            return "verified"
        }
        if lowercased.contains("failed") {
            return "verification failed"
        }
        return summary.replacingOccurrences(of: "_", with: " ")
    }

    private static func supportAndCloseOverflowActions(
        _ context: Context,
        closeTitle: String?
    ) -> [TaskDecisionDockAction] {
        closeOverflowActions(context, closeTitle: closeTitle)
    }

    private static func taskStatusSummary(_ context: Context) -> String {
        if context.isClosed {
            return "Closed"
        }
        return firstNonEmpty(
            [context.review.runOutcomeLabel, context.review.reviewLabel]
                .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .joined(separator: " - "),
            context.status.rawValue
        )
    }

    private static func taskStatusIcon(for status: TaskStatus, isClosed: Bool) -> String {
        if isClosed { return "checkmark.circle.fill" }
        return switch status {
        case .draft: "square.and.pencil"
        case .queued: "play.circle"
        case .running: "dot.radiowaves.left.and.right"
        case .pendingUser: "person.crop.circle.badge.questionmark"
        case .completed: "checkmark.circle"
        case .failed, .budgetExceeded: "exclamationmark.triangle"
        case .cancelled: "xmark.circle"
        }
    }

    private static func taskStatusTone(_ context: Context) -> TaskDecisionDockTone {
        if context.isClosed { return .closed }
        return switch context.status {
        case .running, .queued: .running
        case .pendingUser, .completed, .cancelled: .attention
        case .failed, .budgetExceeded: .failed
        case .draft: .neutral
        }
    }

    private static func missionControlIcon(for tone: MissionControlTone) -> String {
        return switch tone {
        case .verified: "checkmark.seal.fill"
        case .attention: "exclamationmark.circle"
        case .failed: "exclamationmark.triangle.fill"
        case .running: "arrow.triangle.2.circlepath"
        case .neutral: "scope"
        }
    }

    private static func verificationMetricValue(
        mission: MissionControlPresentation,
        verification: TaskVerificationPresentation?
    ) -> String {
        if let verification, verification.summary == "Not automatically verified" {
            return "Not automated"
        }
        return mission.validationSummary
    }

    private static func closeOverflowActions(
        _ context: Context,
        closeTitle: String?
    ) -> [TaskDecisionDockAction] {
        guard context.canToggleDone else { return [] }
        if context.isClosed {
            return [action(
                .reopenTask, title: TaskPresentationState.reopenTaskActionTitle, systemImage: "arrow.uturn.backward",
                help: "Reopen this task to continue working"
            )]
        }
        let title = closeTitle ?? TaskPresentationState.closeTaskActionTitle
        let kind: TaskDecisionDockActionKind = switch title {
        case TaskPresentationState.closeAnywayActionTitle:
            .closeAnyway
        case TaskPresentationState.closeWithoutRunningPlanActionTitle:
            .closeWithoutRunningPlan
        default:
            .closeTask
        }
        return [action(
            kind, title: title, systemImage: "checkmark.circle", help: "Close this task. You can reopen it."
        )]
    }

    private static func firstArtifactAction(_ context: Context) -> TaskDecisionDockAction? {
        guard !context.visibleThreadAffordances.contains(.artifactOpen) else { return nil }
        guard let path = context.artifactPaths.first else { return nil }
        return action(
            .openArtifact,
            title: "Open artifact",
            systemImage: "doc.text.magnifyingglass",
            payload: path,
            help: URL(fileURLWithPath: path).lastPathComponent
        )
    }

    static func checkTimedOutRun(_ runID: UUID) -> TaskDecisionDockAction {
        action(.checkTimedOutRun, title: "Check again", systemImage: "arrow.clockwise", payload: runID.uuidString)
    }

    private static func action(
        _ kind: TaskDecisionDockActionKind,
        title: String,
        systemImage: String,
        payload: String? = nil,
        help: String? = nil,
        isEnabled: Bool = true
    ) -> TaskDecisionDockAction {
        TaskDecisionDockAction(
            kind: kind,
            title: title,
            systemImage: systemImage,
            payload: payload,
            help: help,
            isEnabled: isEnabled
        )
    }

    private static func tone(from tone: MissionControlTone) -> TaskDecisionDockTone {
        switch tone {
        case .verified: .verified
        case .attention: .attention
        case .failed: .failed
        case .running: .running
        case .neutral: .neutral
        }
    }

    private static func tone(from verification: TaskVerificationPresentation) -> TaskDecisionDockTone {
        switch verification.tone {
        case .verified: .verified
        case .attention: .attention
        case .failed: .failed
        case .neutral: .neutral
        }
    }

    private static func appendIfPresent(_ detail: TaskDecisionDockDetail, to output: inout [TaskDecisionDockDetail]) {
        guard !detail.summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        output.append(detail)
    }

    private static func appendIfPresent(_ value: String?, to output: inout [String]) {
        let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmed.isEmpty else { return }
        output.append(trimmed)
    }

    private static func dedupedDetails(_ values: [TaskDecisionDockDetail]) -> [TaskDecisionDockDetail] {
        var seen = Set<String>()
        var result: [TaskDecisionDockDetail] = []
        for value in values {
            let key = "\(value.id):\(value.summary)"
            guard seen.insert(key).inserted else { continue }
            result.append(value)
        }
        return result
    }

    private static func firstNonEmpty(_ values: String?...) -> String {
        for value in values {
            let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !trimmed.isEmpty { return trimmed }
        }
        return ""
    }
}

extension TaskDecisionDockActionKind {
    var closesOrReopensTask: Bool {
        [.closeTask, .closeAnyway, .closeWithoutRunningPlan, .reopenTask].contains(self)
    }
}

private extension TaskDecisionDockActionKind {
    var isDecisionDockUtility: Bool {
        switch self {
        // Outside the recovery warning, where it is the primary action, the
        // review sits beside Details and never widens the decision buttons.
        case .openArtifact, .openPlan, .reportProblem, .reviewProviderReservations:
            true
        case .stop,
             .stopRun,
             .cancelTurnRequest,
             .reviewWorkspaceContinuation,
             .allowOnce,
             .allowSimilar,
             .reviewGitPublish,
             .reviewGitHubReview,
             .reviewConnectorMutation,
             .approveResult,
             .dismissReview,
             .approveCorrection,
             .createCorrectionTask,
             .dismissCorrection,
             .runRepair,
             .connectContainerCredential,
             .runWithoutContainerCredential,
             .runApprovedPlan,
             .runTask,
             .checkTimedOutRun,
             .retry,
             .resume,
             .closeTask,
             .closeAnyway,
             .closeWithoutRunningPlan,
             .reopenTask,
             .switchRuntime:
            false
        }
    }
}
