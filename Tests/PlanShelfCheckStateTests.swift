import Foundation
import SwiftData
import SwiftUI
import Testing
import ASTRAModels
@testable import ASTRA

@Suite("Plan shelf check state")
@MainActor
struct PlanShelfCheckStateTests {
    private static let check = TaskValidationAssertion(
        id: "tests", description: "make test exits successfully", method: .command, command: "make test"
    )

    private func payload(
        _ status: String, planID: UUID = UUID(), assertionID: String = "tests", reason: String? = nil
    ) -> TaskValidationAssertionEventPayload {
        TaskValidationAssertionEventPayload(
            version: 1, planID: planID, assertionID: assertionID, scope: .plan, method: .command,
            required: true, status: status, summary: status, command: "make test", reason: reason
        )
    }

    @Test("Only a check that passed gets the check mark")
    func onlyAPassedCheckGetsTheCheckMark() {
        let states: [PlanShelfCheckState] = [.notRun, .passed, .failed, .couldNotRun, .inconclusive]
        #expect(states.filter { $0.systemImage.hasPrefix("checkmark") } == [.passed])
        #expect(states.filter { $0.color == Stanford.paloAltoGreen } == [.passed])
    }

    @Test("Each recorded result has its own state")
    func eachRecordedResultHasItsOwnState() {
        #expect(PlanShelfCheckState(payload("defined")) == .notRun)
        #expect(PlanShelfCheckState(payload("started")) == .notRun)
        #expect(PlanShelfCheckState(payload("passed")) == .passed)
        #expect(PlanShelfCheckState(payload("failed")) == .failed)
        #expect(PlanShelfCheckState(
            payload("skipped", reason: ValidationService.containerUnavailableReason)) == .couldNotRun)
        #expect(PlanShelfCheckState(payload("skipped", reason: "something newer")) == .inconclusive)
        #expect(PlanShelfCheckState(payload("something newer")) == .notRun)
    }

    /// Validation records an optional check that failed as skipped, and a
    /// required one that waits for a person as failed.
    @Test("The reason decides, whether or not the plan requires the check", arguments: [
        ("expected_text_missing", PlanShelfCheckState.failed),
        ("verifier_failed_assertion", .failed),
        ("artifact_missing", .failed),
        ("verifier_needs_manual_review", .inconclusive),
        ("verifier_runtime_failed", .inconclusive),
        ("manual_review_required", .inconclusive),
        ("manual_review_optional", .notRun),
        ("text_evidence_optional", .notRun)
    ])
    func theReasonDecides(reason: String, expected: PlanShelfCheckState) {
        #expect(PlanShelfCheckState(payload("skipped", reason: reason)) == expected)
        #expect(PlanShelfCheckState(payload("failed", reason: reason)) == expected)
    }

    @Test("The row names a result that needs attention, and only that")
    func theRowNamesAResultThatNeedsAttention() {
        let plain = "Required · \(TaskValidationAssertionMethod.command.displayName) · Plan · make test"
        #expect(PlanShelfPresentation.checkSummary(Self.check, state: .notRun) == plain)
        #expect(PlanShelfPresentation.checkSummary(Self.check, state: .passed) == plain)
        #expect(PlanShelfPresentation.checkSummary(Self.check, state: .couldNotRun)
            == "Could not be checked · \(plain)")
        #expect(PlanShelfPresentation.checkSummary(Self.check, state: .failed) == "Failed · \(plain)")
    }

    @Test("The newest result of this plan decides, through a check that could not run and its retry")
    func theNewestResultOfThisPlanDecides() throws {
        let container = try ModelContainer(
            for: Workspace.self, AgentTask.self, TaskEvent.self, TaskRun.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        let context = container.mainContext
        let task = AgentTask(title: "Plan", goal: "Check it")
        context.insert(task)
        let planID = UUID()
        var time = Date(timeIntervalSince1970: 1_000)
        func record(_ type: String, _ payload: TaskValidationAssertionEventPayload) throws {
            let event = TaskEvent.structuredPayloadEvent(task: task, type: type, payload: payload)
            event.timestamp = time
            time += 1
            context.insert(event)
            try context.save()
        }
        func state() -> PlanShelfCheckState? {
            PlanShelfCheckState.latest(for: task, planID: planID)["tests"]
        }

        #expect(state() == nil)
        try record(TaskValidationEventTypes.assertionDefined, payload("defined", planID: planID))
        #expect(state() == .notRun)
        try record(TaskValidationEventTypes.assertionStarted, payload("started", planID: planID))
        // Stopping the task here records no result, so the check has none.
        #expect(state() == .notRun)
        try record(TaskValidationEventTypes.assertionSkipped, payload(
            "skipped", planID: planID, reason: ValidationService.containerUnavailableReason))
        #expect(state() == .couldNotRun)
        // Another plan of the same task says nothing about this one.
        try record(TaskValidationEventTypes.assertionPassed, payload("passed"))
        #expect(state() == .couldNotRun)
        try record(TaskValidationEventTypes.assertionPassed, payload("passed", planID: planID))
        #expect(state() == .passed)
        // A changed plan defines its checks again, so the old result no longer holds.
        try record(TaskValidationEventTypes.assertionDefined, payload("defined", planID: planID))
        #expect(state() == .notRun)
    }
}
