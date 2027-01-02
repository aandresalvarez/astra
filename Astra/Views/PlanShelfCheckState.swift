import Foundation
import SwiftUI
import ASTRAModels

/// What the task's history says about one check of a plan. A check without a
/// result has not run: it is only defined, was defined again because the plan
/// changed, or was started and stopped. The history cannot tell a check that is
/// still going from one that was stopped, so neither is shown as running.
enum PlanShelfCheckState: Equatable {
    case notRun
    case passed
    case failed
    /// The check could not start, so nothing is known about the work.
    case couldNotRun
    /// There is no answer yet: a person has to look, or the reviewer did not run.
    case inconclusive

    init(_ payload: TaskValidationAssertionEventPayload) {
        self = switch TaskValidationAssertionOutcome(status: payload.status) {
        case .passed: .passed
        case .failed: Self.withoutPass(payload.reason) ?? .failed
        case .skipped: Self.withoutPass(payload.reason) ?? .inconclusive
        case .defined, .started, .reviewed, .unknown: .notRun
        }
    }

    /// An optional check that failed is recorded as skipped, and a required one
    /// that waits for a person as failed, so the reason decides before the status.
    private static func withoutPass(_ reason: String?) -> PlanShelfCheckState? {
        switch reason {
        case ValidationService.containerUnavailableReason:
            .couldNotRun
        case "manual_review_required", "verifier_needs_manual_review", "verifier_runtime_failed":
            .inconclusive
        case "manual_review_optional", "text_evidence_optional":
            .notRun
        case "expected_text_missing", "verifier_failed_assertion", "missing_path", "path_outside_scope",
             "artifact_directory_not_allowed", "artifact_missing":
            .failed
        default:
            nil
        }
    }

    /// The newest state of each check of the plan, by the check's ID.
    static func latest(for task: AgentTask, planID: UUID) -> [String: PlanShelfCheckState] {
        var states: [String: PlanShelfCheckState] = [:]
        for record in TaskHistoryRead.records(for: task, ofTypes: eventTypes) {
            guard case .success(let payload) = ValidationService.decodeAssertionPayloadResult(record.payload),
                  payload.planID == planID else { continue }
            states[payload.assertionID] = PlanShelfCheckState(payload)
        }
        return states
    }

    private static let eventTypes: Set<String> = [
        TaskValidationEventTypes.assertionDefined,
        TaskValidationEventTypes.assertionStarted,
        TaskValidationEventTypes.assertionPassed,
        TaskValidationEventTypes.assertionFailed,
        TaskValidationEventTypes.assertionSkipped,
        TaskValidationEventTypes.assertionReviewed
    ]

    var systemImage: String {
        switch self {
        case .notRun: "circle"
        case .passed: "checkmark.circle.fill"
        case .failed: "xmark.circle.fill"
        case .couldNotRun, .inconclusive: "exclamationmark.circle.fill"
        }
    }

    var color: Color {
        switch self {
        case .notRun: Stanford.textSecondary
        case .passed: Stanford.paloAltoGreen
        case .failed: Stanford.failed
        case .couldNotRun, .inconclusive: Stanford.poppy
        }
    }

    var label: String {
        switch self {
        case .notRun: "Not checked yet"
        case .passed: "Passed"
        case .failed: "Failed"
        case .couldNotRun: TaskPresentationState.notCheckedRunLabel
        case .inconclusive: "Not confirmed"
        }
    }

    /// Named beside the check only when it needs attention, so that color is
    /// never the only sign of it.
    var exceptionLabel: String? {
        switch self {
        case .notRun, .passed: nil
        case .failed, .couldNotRun, .inconclusive: label
        }
    }
}
