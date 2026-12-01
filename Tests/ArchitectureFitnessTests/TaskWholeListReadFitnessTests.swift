import Foundation
import Testing

/// A task's `events` and `artifacts` are lists that hang off the task, and
/// SwiftData loads such a list whole. On macOS 27 that is not only what a
/// reader pays: after every save, the next event created for the task loads
/// every event the task has, and so does asking the list for its count.
///
/// Measured on 2026-11-30 with a 77,000-event task (release build, idle Mac):
/// one event attached after a save, 0.8 to 0.9 s however it is attached; the
/// list's count, 0.78 s; the same count asked of the store, 3 ms; a save with
/// the list loaded, 0.17 to 0.2 s against under 4 ms without it. A turn saves
/// twelve times or more, each followed by a new event.
///
/// The cost ends only when rules stop depending on the list. Until then the
/// number of places that read it must not grow. A rule that needs history
/// asks `TaskHistoryRead` (or a fetch through `TaskOwnerPredicate`) for the
/// rows it uses: by type, by run, by id, or a count.
///
/// The tables hold each file's reads when the rule was written. A file may
/// read less than its entry says; it may not read more, and a file with no
/// entry may not read the list at all. An entry leaves when its file stops
/// reading the list. Comments are not counted.
@Suite("A task's history is read by query, not through its whole list")
struct TaskWholeListReadFitnessTests {
    static let eventReads: [String: Int] = [
        "Astra/Models/AgentTaskForkService.swift": 2,
        "Astra/Models/TaskHistoryRead.swift": 2,
        "Astra/Models/TaskHygiene.swift": 1,
        "Astra/Models/TaskRequestBudget.swift": 1,
        "Astra/Services/Capabilities/TaskTurnIntentResolver.swift": 1,
        "Astra/Services/Git/GitHubReviewPublicationService.swift": 8,
        "Astra/Services/Git/TaskGitPullRequestPublishCoordinator.swift": 3,
        "Astra/Services/Persistence/OriginalGoalDeliveryClassifier.swift": 5,
        "Astra/Services/Persistence/SwiftDataTaskRollbackPreparation.swift": 1,
        "Astra/Services/Persistence/TaskEventTypeLookup.swift": 2,
        "Astra/Services/Persistence/TaskStoreMaintenance.swift": 1,
        "Astra/Services/Persistence/TaskWorkspaceAccess.swift": 2,
        "Astra/Services/Persistence/WorkspaceConfigManager+CodexUsageHistory.swift": 1,
        "Astra/Services/Persistence/WorkspaceConfigManager+TaskMirrorHistory.swift": 4,
        "Astra/Services/Persistence/WorkspaceConfigManager+TaskRecoveryMirror.swift": 2,
        "Astra/Services/Runtime/AgentPromptBuilder.swift": 1,
        "Astra/Services/Runtime/AgentRuntimeLaunchPreflight.swift": 2,
        "Astra/Services/Runtime/AgentRuntimeRunPersistence.swift": 1,
        "Astra/Services/Runtime/AutoConnectorOfferGrant.swift": 3,
        "Astra/Services/Runtime/BrokeredCredentialWithholding.swift": 3,
        "Astra/Services/Runtime/ExternalActionPromptContext.swift": 1,
        "Astra/Services/Runtime/LivePermissionApprovalRecovery.swift": 1,
        "Astra/Services/Runtime/ObjectiveAssessmentService.swift": 1,
        "Astra/Services/Runtime/PermissionApprovalResolutionService.swift": 1,
        "Astra/Services/Runtime/ProviderLaunchSignatureService.swift": 1,
        "Astra/Services/Runtime/RuntimePermissionApprovalGate.swift": 1,
        "Astra/Services/Runtime/RuntimeRecoveryPresentation.swift": 1,
        "Astra/Services/Runtime/RuntimeRecoveryService.swift": 1,
        "Astra/Services/Runtime/RuntimeSensitiveDataLaunchGate.swift": 1,
        "Astra/Services/Runtime/RuntimeSupervisionUsageRecorder.swift": 1,
        "Astra/Services/Runtime/RuntimeTurnSettlementService.swift": 5,
        "Astra/Services/Runtime/TaskPermissionContinuation.swift": 9,
        "Astra/Services/Runtime/TaskRuntimeOutcomeTransition.swift": 3,
        "Astra/Services/Tasks/CodexSessionUsageCorrectionAdmission.swift": 1,
        "Astra/Services/Tasks/CodexSessionUsageCorrectionService.swift": 1,
        "Astra/Services/Tasks/ConnectorMutationCoordinator.swift": 1,
        "Astra/Services/Tasks/DetachedLaunchProjection.swift": 2,
        "Astra/Services/Tasks/ExecutionRequestSubmissionService.swift": 4,
        "Astra/Services/Tasks/MissionControlPresentation.swift": 1,
        "Astra/Services/Tasks/PendingTaskReviewPolicy.swift": 1,
        "Astra/Services/Tasks/TaskComposerCoordinator.swift": 1,
        "Astra/Services/Tasks/TaskExecutionLaunchSnapshotApplicator.swift": 1,
        "Astra/Services/Tasks/TaskForkPolicyService.swift": 1,
        "Astra/Services/Tasks/TaskLifecycleCoordinator.swift": 8,
        "Astra/Services/Tasks/TaskPlanService.swift": 3,
        "Astra/Services/Tasks/TaskPlanStateCacheSignature.swift": 1,
        "Astra/Services/Tasks/TaskQueue.swift": 2,
        "Astra/Services/Tasks/TaskWedgedWorkerLeaseReclaimer.swift": 1,
        "Astra/Services/Tasks/TaskWorktreeCleanupService.swift": 3,
        "Astra/Services/Tasks/TaskWorktreeService.swift": 3,
        "Astra/Services/Validation/MissionHardeningService.swift": 4,
        "Astra/Services/Validation/PlanStepCheckpointVerifier.swift": 1,
        "Astra/Services/Validation/ValidationService.swift": 3,
        "Astra/Views/ChatPanelView.swift": 2,
        "Astra/Views/RuntimeEligibilityPreviewModifier.swift": 1,
        "Astra/Views/TaskMainView.swift": 1,
        "Astra/Views/TaskThreadSnapshot.swift": 3
    ]

    static let artifactReads: [String: Int] = [
        "Astra/Services/Persistence/SwiftDataTaskRollbackPreparation.swift": 1,
        "Astra/Services/Persistence/TaskArtifactPersistenceService.swift": 8,
        "Astra/Services/Persistence/TaskContextStateReferences.swift": 1,
        "Astra/Services/Persistence/TaskOutputObservation.swift": 1,
        "Astra/Services/Persistence/TaskRelatedOutputFolders.swift": 1,
        "Astra/Services/Persistence/WorkspaceConfigManager.swift": 1,
        "Astra/Services/Runtime/AgentPromptBuilder.swift": 1,
        "Astra/Services/Runtime/AgentRuntimeRunPersistence.swift": 1,
        "Astra/Services/Tasks/DetachedLaunchProjection.swift": 2,
        "Astra/Services/Tasks/MissionControlPresentation.swift": 1,
        "Astra/Services/Tasks/TaskExecutionLaunchSnapshotApplicator.swift": 1,
        "Astra/Services/Tasks/TaskForkPolicyService.swift": 1,
        "Astra/Services/Tasks/TaskQueue+ScheduleResults.swift": 1,
        "Astra/Services/Tasks/TaskWorkerHandoffService.swift": 1,
        "Astra/Services/Validation/TaskDeliverableExpectation.swift": 1,
        "Astra/Views/TaskMainViewDecisionArtifacts.swift": 1
    ]

    @Test("No file reads a task's event or artifact list in more places than it did")
    func wholeListReadsDoNotGrow() throws {
        let found = try Self.readsBySourceFile()
        for (list, allowed) in [("events", Self.eventReads), ("artifacts", Self.artifactReads)] {
            let counted = found[list] ?? [:]
            let grown = counted
                .filter { $0.value > (allowed[$0.key] ?? 0) }
                .map { "\($0.key): \($0.value), allowed \(allowed[$0.key] ?? 0)" }
                .sorted()
            #expect(grown.isEmpty, """
                New reads of a task's whole `\(list)` list: \(grown). Loading the list costs time in \
                proportion to the task's whole history, and keeps the next save and the next new row slow. \
                Fetch the rows the rule needs instead: `TaskHistoryRead`, or a query through `TaskOwnerPredicate`.
                """)
            let finished = allowed.keys.filter { counted[$0] == nil }.sorted()
            #expect(finished.isEmpty, "These files no longer read the `\(list)` list; remove their entries: \(finished)")
        }
    }

    @Test("The counter sees a task's list reads and nothing else")
    func counterTellsListReadsApart() {
        let source = """
        let count = task.events.count
        for event in launchTask.events where event.type == kind { }
        let keyPath = \\AgentTask.events
        let files = task?.artifacts ?? []
        let page = page.events + tail.events // task.events used to be read here
        let rows = TaskHistoryRead.events(for: task, runID: run.id)
        /// `task.artifacts` is described, not read.
        let attached = task.eventsByType
        """
        let reads = Self.reads(in: source)
        #expect(reads["events"] == 3)
        #expect(reads["artifacts"] == 1)
    }

    static func reads(in text: String) -> [String: Int] {
        var reads: [String: Int] = [:]
        for line in text.components(separatedBy: "\n") {
            let code = line.components(separatedBy: "//").first ?? ""
            let range = NSRange(code.startIndex..., in: code)
            for match in pattern.matches(in: code, range: range) {
                guard let list = Range(match.range(at: 1), in: code) else { continue }
                reads[String(code[list]), default: 0] += 1
            }
        }
        return reads
    }

    private static let pattern: NSRegularExpression = {
        // A receiver whose name ends in "task" (`task`, `launchTask`, `AgentTask`).
        try! NSRegularExpression(pattern: #"\b[A-Za-z_]*[tT]ask[?!]?\.(events|artifacts)\b"#)
    }()

    private static func readsBySourceFile() throws -> [String: [String: Int]] {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let appRoot = root.appendingPathComponent("Astra")
        let enumerator = try #require(FileManager.default.enumerator(at: appRoot, includingPropertiesForKeys: nil))
        var found: [String: [String: Int]] = [:]
        for case let url as URL in enumerator where url.pathExtension == "swift" {
            let text = try String(contentsOf: url, encoding: .utf8)
            guard text.contains(".events") || text.contains(".artifacts") else { continue }
            let relative = String(url.path.dropFirst(root.path.count + 1))
            for (list, count) in reads(in: text) {
                found[list, default: [:]][relative] = count
            }
        }
        return found
    }
}
