import Foundation
import ASTRAModels

/// One plain sentence that says what a task that needs input waits for.
///
/// A task does not ask in free text: it stopped for a permission, a policy, a
/// check or a boundary. The sentence follows the card at the bottom of the open
/// task (`TaskDecisionDockPresentation`), in the same order. A reason that this
/// does not know gives no sentence, because a wrong one is worse than none.
enum TaskWaitingText {
    enum Publication: Equatable, Sendable {
        case notRequested, pending, published
    }

    /// What the store says about the last run of the task.
    struct Evidence: Equatable, Sendable {
        /// The payload of the newest permission request that is still open.
        var permissionRequest: String?
        var stopReason: TaskRunStopReason?
        var launchBlock: TaskRunLaunchBlockPayload?
        var isCredentialQuestionOpen = false
        var publication = Publication.notRequested
        /// The person dismissed this run, and then opened the task again.
        var isDismissed = false
    }

    static func sentence(for evidence: Evidence) -> String? {
        if let request = evidence.permissionRequest {
            // For a change of a page the question itself says more.
            let approval = RuntimePermissionApprovalText(payload: request)
            return cleaned(approval.pageChange?.title ?? approval.decisionBody)
        }
        guard !evidence.isDismissed, let reason = evidence.stopReason else { return nil }

        if reason.isPolicyBlocked {
            return evidence.launchBlock.flatMap { cleaned($0.title) } ?? "A policy stopped this run before it finished."
        }
        switch reason {
        case .externalOutcomePending:
            switch evidence.publication {
            // ASTRA prepares the draft only when the person asks for the review.
            case .pending: return "The pull request of this task needs your review before ASTRA publishes it."
            case .notRequested: return "The work is finished, but ASTRA has not confirmed it on GitHub."
            case .published: return nil
            }
        case .noUsableResult:
            return "The run ended without a usable result."
        case .validationNotRun:
            return "A required check did not run, so the result needs your review."
        case .validationContractFailed, .inferredValidationFailed, .deliverableVerificationFailed:
            return "The result did not pass its checks."
        case .providerTurnEndMissing:
            return "The provider stopped before it confirmed the end of its turn."
        case .providerPermissionDeniedAfterApproval:
            return "The provider refused an action that you had approved."
        default:
            break
        }
        switch reason.rawValue {
        case ContainerCredentialTrustEvent.stopReason:
            return evidence.isCredentialQuestionOpen ? ContainerCredentialQuestion.title : nil
        case ContainerCredentialTrustEvent.refusedStopReason:
            return "ASTRA did not start the container, to protect your Google credential."
        default:
            return launchSentences[reason.rawValue]
        }
    }

    /// Mostly reasons without a typed constant. In all of them but the first two
    /// the provider never started.
    private static let launchSentences = [
        "permission_delivery_uncertain": "ASTRA saved your approval, but it cannot confirm what the provider did.",
        "permission_unresumable": "The run stopped at an action that ASTRA cannot approve safely.",
        "capability_runtime_resources_missing": "A capability this task needs is not set up, so the run did not start.",
        "connector_preflight_failed": "A connection this task needs was not ready, so the run did not start.",
        "mcp_server_executable_missing": "A tool this task needs is not installed, so the run did not start.",
        "sandbox_unavailable": "ASTRA could not set up the macOS sandbox, so the run did not start.",
        "read_only_input_boundary_unavailable": "ASTRA could not protect the read-only files, so the run did not start.",
        "launch_resource_unresolved": "ASTRA could not prepare something this run needs, so it did not start.",
        "execution_environment_unavailable": "The environment of this task is not available, so the run did not start.",
        "host_control_transport_unavailable": "ASTRA could not set up its own tools, so the run did not start.",
        "host_control_broker_unavailable": "ASTRA could not set up its own tools, so the run did not start.",
        "credential_native_access_unavailable": "The provider cannot use the Git or SSH credentials this task needs.",
        "provider_native_file_read_unavailable": "The provider cannot read a file this task needs.",
        "repository_instruction_policy_unsupported": "Copilot needs an update, or another instruction setting, to run this task.",
        "docker_daemon_unavailable": "Docker is not running or not installed, so the run did not start.",
        "docker_image_unavailable": "The container image of this task is not available, so the run did not start.",
        "docker_context_unapproved": "Docker is set to use another computer, so the run did not start.",
        "docker_mount_failed": "Docker could not open the folders of this task, so the run did not start.",
        "docker_launch_failed": "Docker could not start the container of this task.",
        "docker_provider_executable_missing": "The container image does not have what this task needs to run.",
        "workspace_not_found": "The folder of this workspace was not found, so the run did not start."
    ]

    /// One line that ends like a sentence.
    private static func cleaned(_ text: String) -> String? {
        let line = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard let last = line.last else { return nil }
        return ".?!…".contains(last) ? line : line + "."
    }
}
