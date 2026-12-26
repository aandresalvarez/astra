import Foundation
import SwiftUI
import ASTRAModels

/// What the task's history says about one check of a plan. A check that is only
/// defined, or was defined again because the plan changed, has not run.
enum PlanShelfCheckState: Equatable {
    case notRun
    case running
    case passed
    case failed
    /// The check could not start, so nothing is known about the work.
    case couldNotRun
    /// The check ran and gave no answer, and the plan does not require one.
    case inconclusive

    init(_ payload: TaskValidationAssertionEventPayload) {
        self = switch TaskValidationAssertionOutcome(status: payload.status) {
        case .passed: .passed
        case .failed: .failed
        case .started: .running
        case .skipped: payload.reason == ValidationService.containerUnavailableReason ? .couldNotRun : .inconclusive
        case .defined, .reviewed, .unknown: .notRun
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
        case .running: "circle.dotted"
        case .passed: "checkmark.circle.fill"
        case .failed: "xmark.circle.fill"
        case .couldNotRun, .inconclusive: "exclamationmark.circle.fill"
        }
    }

    var color: Color {
        switch self {
        case .notRun, .running: .secondary
        case .passed: Stanford.paloAltoGreen
        case .failed: Stanford.failed
        case .couldNotRun, .inconclusive: Stanford.poppy
        }
    }

    var label: String {
        switch self {
        case .notRun: "Not checked yet"
        case .running: "Checking"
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
        case .notRun, .running, .passed: nil
        case .failed, .couldNotRun, .inconclusive: label
        }
    }
}
