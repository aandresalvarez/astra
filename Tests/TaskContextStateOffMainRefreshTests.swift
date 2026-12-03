import Foundation
import SwiftData
import Testing
import ASTRACore
import ASTRAModels
@testable import ASTRAPersistence
@testable import ASTRA

/// `refreshLoadingOffMainActor` exists only to keep the task folder resolve and
/// the `current_state.json` read off the main actor. It must therefore leave
/// exactly the state `refresh` would, or task open would silently diverge from
/// the durable launch path that still calls `refresh`.
@Suite("Context state refresh off the main actor", .serialized)
@MainActor
struct TaskContextStateOffMainRefreshTests {
    @Test("The off-actor refresh writes the state the synchronous one would")
    func offActorRefreshMatchesSynchronousRefresh() async throws {
        let fixture = try makeFixture("equivalence")
        defer { fixture.cleanup() }
        let path = URL(fileURLWithPath: fixture.folder)
            .appendingPathComponent(TaskContextStateManager.jsonFileName)

        // Seed durable state the refresh has to carry forward, so the
        // comparison can tell "read the file and reconciled it" apart from
        // "rebuilt from the model". Without this both paths would agree
        // trivially on a fresh task.
        var seeded = try #require(TaskContextStateManager.load(taskFolder: fixture.folder))
        seeded.objectiveAssessment = TaskContextState.ObjectiveAssessment(
            verdict: "superseded",
            currentObjective: "Preserve the imported pivot",
            assessedAtTurn: 7,
            inputHash: "input-hash"
        )
        seeded.turns = [TaskContextState.Turn(
            turn: 1,
            ask: "Seeded ask",
            summary: "Seeded summary",
            filesChanged: ["seeded.swift"],
            blockers: [],
            runStatus: "completed"
        )]
        #expect(TaskContextStateManager.saveState(seeded, taskFolder: fixture.folder).didSave)
        let seededBytes = try Data(contentsOf: path)

        // Same task down both paths, so any difference is the code's, not the
        // fixture's: two tasks would differ by id in `objective.sourcePointers`
        // whatever the refresh did.
        TaskContextStateManager.refresh(task: fixture.task)
        let expected = try #require(TaskContextStateManager.load(taskFolder: fixture.folder))

        try seededBytes.write(to: path)
        await TaskContextStateManager.refreshLoadingOffMainActor(task: fixture.task)
        var actual = try #require(TaskContextStateManager.load(taskFolder: fixture.folder))

        // `updatedAt` is a wall clock; everything else must match exactly.
        actual.updatedAt = expected.updatedAt
        #expect(actual == expected)
        #expect(actual.objectiveAssessment?.currentObjective == "Preserve the imported pivot")
        // Turns live only in the file, so this is the part of `existing` that
        // nothing else can reconstruct.
        #expect(actual.turns.map(\.ask) == ["Seeded ask"])
    }

    @Test("The off-actor refresh creates the state file when none exists yet")
    func offActorRefreshCreatesMissingState() async throws {
        let fixture = try makeFixture("missing")
        defer { fixture.cleanup() }
        let path = URL(fileURLWithPath: fixture.folder)
            .appendingPathComponent(TaskContextStateManager.jsonFileName)
        try? FileManager.default.removeItem(at: path)
        #expect(FileManager.default.fileExists(atPath: path.path) == false)

        await TaskContextStateManager.refreshLoadingOffMainActor(task: fixture.task)

        #expect(FileManager.default.fileExists(atPath: path.path))
    }

    @Test("An applied off-actor refresh reports where its time went")
    func offActorRefreshReportsTiming() async throws {
        let fixture = try makeFixture("timing")
        defer { fixture.cleanup() }
        let path = URL(fileURLWithPath: fixture.folder)
            .appendingPathComponent(TaskContextStateManager.jsonFileName)
        try? FileManager.default.removeItem(at: path)

        var timings: [TaskContextStateManager.RefreshTiming] = []
        await TaskContextStateManager.refreshLoadingOffMainActor(task: fixture.task) { timings.append($0) }

        let timing = try #require(timings.first)
        #expect(timings.count == 1)
        #expect(timing.attempts == 1)
        #expect(timing.saved)
        #expect(timing.loadMilliseconds >= 0 && timing.applyMilliseconds >= 0)
        #expect(timing.totalMilliseconds >= timing.applyMilliseconds)
    }

    @Test("A second off-actor refresh over unchanged state rewrites nothing")
    func repeatedOffActorRefreshIsANoOp() async throws {
        let fixture = try makeFixture("noop")
        defer { fixture.cleanup() }
        await TaskContextStateManager.refreshLoadingOffMainActor(task: fixture.task)
        let path = URL(fileURLWithPath: fixture.folder)
            .appendingPathComponent(TaskContextStateManager.jsonFileName)
        let firstModified = try modificationDate(of: path)

        await TaskContextStateManager.refreshLoadingOffMainActor(task: fixture.task)

        // The no-op guard in `applyRefresh` is what keeps task open off the
        // encode-and-write path; losing it would not fail any assertion above.
        #expect(try modificationDate(of: path) == firstModified)
    }

    /// The task view reloads its mission-control cache on the save
    /// announcement, and reloads on its own after a refresh only when that
    /// refresh announced nothing. So the report has to match the announcement
    /// exactly: a false "saved" leaves a migrated folder unread, and a missed
    /// one reads the file twice.
    @Test("A refresh reports exactly the saves it announced")
    func refreshReportsTheSavesItAnnounced() async throws {
        let fixture = try makeFixture("reported")
        defer { fixture.cleanup() }
        let path = URL(fileURLWithPath: fixture.folder)
            .appendingPathComponent(TaskContextStateManager.jsonFileName)
        try? FileManager.default.removeItem(at: path)
        let taskID = fixture.task.id
        var announced = 0
        let token = NotificationCenter.default.addObserver(
            forName: .taskContextStateDidSave,
            object: nil,
            queue: nil
        ) { notification in
            guard (notification.object as? TaskContextStateSave)?.taskID == taskID else { return }
            announced += 1
        }
        defer { NotificationCenter.default.removeObserver(token) }

        // No state yet: the refresh writes it, and says so.
        #expect(await TaskContextStateManager.refreshLoadingOffMainActor(task: fixture.task))
        #expect(announced == 1)
        // Nothing moved: no write, no announcement, and it says that too.
        #expect(await TaskContextStateManager.refreshLoadingOffMainActor(task: fixture.task) == false)
        #expect(TaskContextStateManager.refresh(task: fixture.task) == false)
        #expect(announced == 1)
    }

    @Test("A write that lands during the off-actor read is not overwritten")
    func concurrentWriteIsNotClobbered() async throws {
        let fixture = try makeFixture("clobber")
        defer { fixture.cleanup() }
        // Inserted and saved so the refresh's derived fields actually move:
        // a refresh that finds nothing to change returns before saving, and
        // then there is no overwrite to catch.
        let run = TaskRun(task: fixture.task)
        run.status = .completed
        run.setOutput("answer")
        run.completedAt = Date()
        fixture.container.mainContext.insert(run)
        try fixture.container.mainContext.save()

        // Land a durable write in the window between the off-actor read and
        // the apply — the interleaving that made this revalidation necessary.
        TaskContextStateManager.interleaveForTesting = {
            TaskContextStateManager.recordTurn(
                task: fixture.task,
                run: run,
                message: "turn recorded mid-refresh"
            )
        }
        defer { TaskContextStateManager.interleaveForTesting = nil }

        await TaskContextStateManager.refreshLoadingOffMainActor(task: fixture.task)

        // Without the stamp check the refresh derives from the snapshot it read
        // before that write and saves over it, silently dropping the turn.
        let state = try #require(TaskContextStateManager.load(taskFolder: fixture.folder))
        #expect(state.turns.contains { $0.ask == "turn recorded mid-refresh" })
    }

    @Test("A write landing inside the off-actor read is not overwritten")
    func writeDuringReadIsNotClobbered() async throws {
        let fixture = try makeFixture("straddle")
        defer { fixture.cleanup() }
        let run = TaskRun(task: fixture.task)
        run.status = .completed
        run.setOutput("answer")
        run.completedAt = Date()
        fixture.container.mainContext.insert(run)
        try fixture.container.mainContext.save()
        let folder = fixture.folder

        // Straddle the read itself, not the window after it: stamping only
        // after the read would describe this writer's file, so the check at the
        // apply would match and put the pre-write snapshot back over it.
        TaskContextStateManager.interleaveDuringLoadForTesting = {
            guard var state = TaskContextStateManager.load(taskFolder: folder) else { return }
            state.turns.append(TaskContextState.Turn(
                turn: 99,
                ask: "written during the read",
                summary: "",
                filesChanged: [],
                blockers: [],
                runStatus: "completed"
            ))
            _ = TaskContextStateManager.saveState(state, taskFolder: folder)
        }
        defer { TaskContextStateManager.interleaveDuringLoadForTesting = nil }

        await TaskContextStateManager.refreshLoadingOffMainActor(task: fixture.task)

        let state = try #require(TaskContextStateManager.load(taskFolder: folder))
        #expect(state.turns.contains { $0.ask == "written during the read" })
    }

    @Test("The off-actor load never quarantines; recovery stays on the actor")
    func detachedLoadDoesNotQuarantine() async throws {
        let fixture = try makeFixture("quarantine")
        defer { fixture.cleanup() }
        let folder = fixture.folder
        let path = URL(fileURLWithPath: folder)
            .appendingPathComponent(TaskContextStateManager.jsonFileName)
        try "{ not json".write(to: path, atomically: true, encoding: .utf8)

        // Sampled off the actor, immediately after the load: quarantining
        // *moves* the file, and doing that here races every writer — it can
        // observe the corruption, let `recordTurn` replace the file with good
        // state, then quarantine that new file and lose the turn.
        nonisolated(unsafe) var quarantinedDuringLoad = true
        TaskContextStateManager.interleaveDuringLoadForTesting = {
            quarantinedDuringLoad = !Self.corruptCopies(in: folder).isEmpty
        }
        defer { TaskContextStateManager.interleaveDuringLoadForTesting = nil }

        await TaskContextStateManager.refreshLoadingOffMainActor(task: fixture.task)

        #expect(quarantinedDuringLoad == false, "the detached half must not write")
        // The recovery itself still has to happen — just under the actor.
        #expect(!Self.corruptCopies(in: folder).isEmpty, "the corrupt file must still be quarantined")
    }

    @Test("A missing state file uses the precomputed inventory, not a rescan")
    func missingStateFileDoesNotRescanOnTheActor() async throws {
        let fixture = try makeFixture("missing-fast")
        defer { fixture.cleanup() }
        let path = URL(fileURLWithPath: fixture.folder)
            .appendingPathComponent(TaskContextStateManager.jsonFileName)
        try FileManager.default.removeItem(at: path)
        TaskContextStateManager.fallbackCountForTesting = 0

        await TaskContextStateManager.refreshLoadingOffMainActor(task: fixture.task)

        // A missing file is the ordinary case for a new or imported task and
        // needs no recovery, so it must not cost the main-actor rescan that
        // every unhealthy status does.
        #expect(TaskContextStateManager.fallbackCountForTesting == 0)
        #expect(FileManager.default.fileExists(atPath: path.path))
    }

    @Test("A load invalidated once is retried off the actor, not rescanned on it")
    func invalidatedLoadRetriesOffActor() async throws {
        let fixture = try makeFixture("retry")
        defer { fixture.cleanup() }
        let folder = fixture.folder
        TaskContextStateManager.fallbackCountForTesting = 0
        TaskContextStateManager.revalidationRetryCountForTesting = 0

        // Replaces the state file on the first attempt only, so it is settled
        // by the second. Recovering from this by redoing the refresh under the
        // actor would spend exactly what moving the read off it saved.
        nonisolated(unsafe) var perturbed = false
        TaskContextStateManager.interleaveForTesting = {
            guard !perturbed else { return }
            perturbed = true
            guard var state = TaskContextStateManager.load(taskFolder: folder) else { return }
            state.turns.append(TaskContextState.Turn(
                turn: 42,
                ask: "written between load and apply",
                summary: "",
                filesChanged: [],
                blockers: [],
                runStatus: "completed"
            ))
            _ = TaskContextStateManager.saveState(state, taskFolder: folder)
        }
        defer { TaskContextStateManager.interleaveForTesting = nil }

        await TaskContextStateManager.refreshLoadingOffMainActor(task: fixture.task)

        #expect(TaskContextStateManager.revalidationRetryCountForTesting == 1, "the stale load must be retried")
        #expect(TaskContextStateManager.fallbackCountForTesting == 0, "the retry must not cost a main-actor redo")
        let state = try #require(TaskContextStateManager.load(taskFolder: folder))
        #expect(state.turns.contains { $0.ask == "written between load and apply" })
    }

    /// The derive reads `task.events` through a one-pass index of per-helper
    /// buckets instead of a full scan per helper. An index whose every bucket
    /// holds every event is exactly what the helpers scanned before, so the
    /// two must derive identical state for a history touching every bucket.
    /// The two cases swap which verification source is newest, since the
    /// derive reports only the newer one.
    @Test("The bucketed event index derives what full event scans derive", arguments: [true, false])
    func bucketedEventIndexMatchesFullScans(withPlanContract: Bool) throws {
        let fixture = try makeFixture("event-index-\(withPlanContract)")
        defer { fixture.cleanup() }
        let task = fixture.task
        let context = fixture.container.mainContext
        try addEveryBucketedEventKind(to: task, withPlanContract: withPlanContract, in: context)
        // Blocked mode is what makes the derive read blocking events at all.
        task.status = .pendingUser

        let bucketed = TaskContextEventIndex(task: task)
        let everyEvent = TaskContextEventIndex(
            unbucketed: task.events,
            pendingTurnMessageIDs: bucketed.pendingTurnMessageIDs
        )
        #expect(bucketed.pendingTurnMessageIDs.count == 1)
        #expect(bucketed.userMessages.count < task.events.count)

        func derive(_ events: TaskContextEventIndex) throws -> TaskContextState {
            TaskContextStateManager.applyRefresh(existing: nil, folder: fixture.folder, task: task, followUpMessage: "", events: events)
            var state = try #require(TaskContextStateManager.load(taskFolder: fixture.folder))
            state.updatedAt = ""
            return state
        }
        let expected = try derive(everyEvent)
        let actual = try derive(bucketed)
        #expect(actual == expected)

        // Each bucket reaches the derive: emptying any one of them changes the
        // state, so a bucket missing a type its helper reads cannot pass above.
        var buckets: [(String, WritableKeyPath<TaskContextEventIndex, [TaskEvent]>)] = [
            ("userMessages", \.userMessages), ("assistantReplies", \.assistantReplies),
            ("blocking", \.blocking), ("validationContract", \.validationContract),
            ("validationAssertions", \.validationAssertions), ("handoffs", \.handoffs),
            ("corrective", \.corrective)
        ]
        buckets.append(withPlanContract
            ? ("deliverableVerification", \.deliverableVerification)
            : ("validation", \.validation))
        for (name, bucket) in buckets {
            var emptied = bucketed
            emptied[keyPath: bucket] = []
            #expect(try derive(emptied) != expected, "emptying \(name) left the state unchanged")
        }
        var unfiltered = bucketed
        unfiltered.pendingTurnMessageIDs = []
        #expect(try derive(unfiltered) != expected, "pending turn messages were not hidden")

        // Guards the fixture: each helper the index feeds produced something,
        // so the equality above compared real derivations, not empty ones.
        #expect(actual.mode == .blocked)
        #expect(!actual.blockers.isEmpty)
        #expect(!actual.openQuestions.isEmpty)
        #expect(actual.startingRequest == "Build the quarterly report")
        #expect(actual.currentObjective == "ship the CSV export")
        #expect(actual.standingInstructions?.map(\.text).contains("Keep the old column order") == true)
        #expect(actual.standingInstructions?.map(\.text).contains("The goal is to rewrite it in Rust") == false)
        #expect(actual.verification.strategy == (withPlanContract ? "deliverable_verification" : "validation_contract"))
        #expect(actual.validationContract?.assertions.isEmpty == false)
        #expect(actual.latestHandoff?.suggestedNextAction == "Re-run the export")
        #expect(actual.correctiveWork?.count == 1)
        #expect(actual.nextLikelyAction?.contains("corrective work") == true)
    }

    @Test("Equal-time contract events agree with verification regardless of enumeration order", arguments: [false, true])
    func contractFallbackTieOrder(reverse: Bool) throws {
        let f = try makeFixture("contract-tie")
        defer { f.cleanup() }
        let planID = UUID()
        let events = try ["passed", "failed"].enumerated().map { offset, status in
            let payload = TaskValidationContractEventPayload(version: 1, planID: planID, status: status,
                requiredPassed: status == "passed" ? 1 : 0, requiredTotal: 1,
                failedRequiredAssertionIDs: status == "failed" ? ["csv"] : [], summary: status)
            let event = TaskEvent(task: f.task,
                type: status == "passed" ? TaskValidationEventTypes.contractPassed : TaskValidationEventTypes.contractFailed,
                payload: String(decoding: try TaskEventPayloadCodec.makeISO8601Encoder().encode(payload), as: UTF8.self))
            event.id = UUID(uuidString: offset == 0 ? "00000000-0000-0000-0000-000000000001" : "FFFFFFFF-FFFF-FFFF-FFFF-FFFFFFFFFFFF")!
            event.timestamp = Date(timeIntervalSince1970: 100)
            f.container.mainContext.insert(event)
            return event
        }
        var index = TaskContextEventIndex(task: f.task)
        index.validationContract = reverse ? events.reversed() : events
        index.validation = index.validationContract
        TaskContextStateManager.applyRefresh(existing: nil, folder: f.folder, task: f.task, followUpMessage: "", events: index)
        let state = try #require(TaskContextStateManager.load(taskFolder: f.folder))
        #expect(state.validationContract?.status == "failed")
        #expect(state.verification.status == "failed")
    }

    private func addEveryBucketedEventKind(to task: AgentTask, withPlanContract: Bool, in context: ModelContext) throws {
        var clock: TimeInterval = 1_000
        @discardableResult
        func add(_ type: String, _ payload: String, sameInstant: Bool = false) -> TaskEvent {
            if !sameInstant { clock += 1 }
            let event = TaskEvent(task: task, type: type, payload: payload)
            event.timestamp = Date(timeIntervalSince1970: clock)
            context.insert(event)
            return event
        }
        func json<T: Encodable>(_ value: T) throws -> String {
            String(decoding: try TaskEventPayloadCodec.makeISO8601Encoder().encode(value), as: UTF8.self)
        }

        let planID = UUID()
        if withPlanContract {
            let plan = TaskPlanPayload(
                planID: planID,
                title: "Report plan",
                goal: "Build the quarterly report",
                steps: [TaskPlanPayloadStep(id: "export", title: "Export the report")],
                validationContract: TaskValidationContract(assertions: [
                    TaskValidationAssertion(id: "csv", scope: .plan, description: "CSV opens", method: .command, command: "true"),
                    TaskValidationAssertion(id: "totals", scope: .plan, description: "Totals match", method: .command, command: "true")
                ])
            )
            add(TaskPlanEventTypes.created, TaskPlanService.encodePlanPayload(plan))
            add(TaskPlanEventTypes.approved, TaskPlanService.encodePlanPayload(plan))
        }

        add("user.message", "Build the quarterly report")
        add("tool.call", "noise between buckets", sameInstant: true)
        add(TaskPlanConversationEventTypes.userMessage, "Keep the old column order")
        add("user.message", "ok proceed")
        add("user.message", "Actually, the new goal is to ship the CSV export")
        let pending = add("user.message", "The goal is to rewrite it in Rust")
        context.insert(TaskTurnRequest(task: task, messageEventID: pending.id, sequence: 1, state: .waitingForWorker))

        add("agent.response", "Done with the draft.\nShould totals include tax?")
        add(TaskPlanConversationEventTypes.assistantMessage, "Which quarter do you mean?", sameInstant: true)
        func addDeliverableVerification() throws {
            add(TaskDeliverableVerificationEventTypes.reviewNeeded, try json(TaskDeliverableVerificationEventPayload(
                version: 1, profile: .dataArtifact, level: .needsHumanReview, status: "review_needed",
                canComplete: false, requiresHumanReview: true, summary: "Spot-check the CSV",
                checks: [TaskDeliverableCheck(id: "open", title: "Opens", status: .passed, summary: "Opens cleanly")],
                evidencePaths: ["/tmp/report.csv"], verifiedAt: Date(timeIntervalSince1970: clock)
            )))
        }
        // The derive reports whichever verification source is newer.
        if !withPlanContract {
            try addDeliverableVerification()
        }
        add("permission.denied", "Write to /etc denied")
        add("budget.exceeded", "Token budget exceeded")
        add("error", "Network unreachable")
        add("error", "\(ValidationOutcomeMarker.testsFailed.rawValue): 2 failing")
        add("task.completed", "\(ValidationOutcomeMarker.testsPassed.rawValue) after retry")

        for (id, status) in [("csv", "started"), ("csv", "failed"), ("totals", "passed")] {
            add(status == "started" ? TaskValidationEventTypes.assertionStarted
                : status == "failed" ? TaskValidationEventTypes.assertionFailed : TaskValidationEventTypes.assertionPassed,
                try json(TaskValidationAssertionEventPayload(
                    version: 1, planID: planID, assertionID: id, scope: .plan, method: .command,
                    required: true, status: status, summary: "\(id) \(status)"
                )))
        }
        add(TaskValidationEventTypes.contractCreated, try json(TaskValidationContractEventPayload(
            version: 1, planID: planID, status: "running", requiredPassed: 0, requiredTotal: 2,
            failedRequiredAssertionIDs: [], summary: "Contract created"
        )))
        add(TaskValidationEventTypes.contractFailed, try json(TaskValidationContractEventPayload(
            version: 1, planID: planID, status: "failed", requiredPassed: 1, requiredTotal: 2,
            failedRequiredAssertionIDs: ["csv"], summary: "CSV failed"
        )))

        for (index, type) in [TaskHandoffEventTypes.created, TaskHandoffEventTypes.updated].enumerated() {
            add(type, try json(TaskWorkerHandoffPayload(
                version: 1, runID: UUID(), taskStatus: "pendingUser", runStatus: "completed",
                completedWork: ["Draft \(index)"], unfinishedWork: ["CSV"], commands: [], filesChanged: [],
                artifactsCreated: [], validationEvidence: [], blockers: [], risks: [],
                suggestedNextAction: index == 0 ? "Draft again" : "Re-run the export", createdAt: "2026-10-20T00:00:00Z"
            )))
        }
        for status in ["proposed", "approved"] {
            add(status == "proposed" ? TaskCorrectiveEventTypes.stepCreated : TaskCorrectiveEventTypes.stepApproved,
                try json(TaskCorrectiveStepPayload(
                    version: 1, planID: planID, failedAssertionID: "csv", failureSummary: "CSV failed",
                    suggestedRepair: "Quote the commas", status: status, createdAt: "2026-10-20T00:00:00Z"
                )))
        }
        if withPlanContract {
            try addDeliverableVerification()
        }
        try context.save()
    }

    /// The point of the observation: the apply must not touch the output
    /// folder at all, however big it is — no scan, and no symlink-resolving
    /// visibility or existence check per path. Counted rather than timed,
    /// because wall-clock budgets are unreliable under a parallel suite and a
    /// count of zero is independent of folder size by construction. It must
    /// also derive exactly what the on-actor scan does.
    @Test("The apply answers every output question from the off-actor observation")
    func applyDoesNoOutputFilesystemWork() async throws {
        let fixture = try makeFixture("observation")
        defer { fixture.cleanup() }
        let path = URL(fileURLWithPath: fixture.folder)
            .appendingPathComponent(TaskContextStateManager.jsonFileName)
        let seededBytes = try Data(contentsOf: path)
        try populateOutputs(fixture)

        TaskContextStateManager.refresh(task: fixture.task)
        let expected = try #require(TaskContextStateManager.load(taskFolder: fixture.folder))

        // Back to the state from before the outputs, so the off-actor
        // refresh has the same derive to do and a save to make.
        try seededBytes.write(to: path)
        TaskOutputPathResolver.liveScanCountForTesting = 0
        TaskOutputPathResolver.liveLookupCountForTesting = 0
        TaskContextStateManager.fallbackCountForTesting = 0
        #expect(await TaskContextStateManager.refreshLoadingOffMainActor(task: fixture.task))

        #expect(TaskContextStateManager.fallbackCountForTesting == 0)
        #expect(TaskOutputPathResolver.liveScanCountForTesting == 0, "the apply rescanned the output folder")
        #expect(TaskOutputPathResolver.liveLookupCountForTesting == 0, "the apply checked a path on the actor")
        var actual = try #require(TaskContextStateManager.load(taskFolder: fixture.folder))
        actual.updatedAt = expected.updatedAt
        #expect(actual == expected)
        // The fixture has to reach every kind of answer, or equality proves
        // nothing about the ones it skipped.
        #expect(actual.artifacts.contains { $0.path.hasSuffix("reports/missing.md") && $0.isStale })
        #expect(actual.artifacts.contains { $0.path.hasSuffix("nested/deep/data.csv") && !$0.isStale })
        #expect(actual.changedFiles.contains { $0.path.hasSuffix("src/app.swift") })
        #expect(actual.changedFiles.contains { $0.path.hasSuffix("reports/report_19.md") })
        #expect(!actual.filesChanged.contains { $0.contains(".venv") })
    }

    /// The observation covers the paths the model held when the refresh
    /// started. One recorded during the hop is answered live — a lookup for
    /// that path, not a rescan — rather than dropped.
    @Test("A file change recorded during the hop is still classified")
    func changeRecordedDuringHopIsClassifiedLive() async throws {
        let fixture = try makeFixture("late-change")
        defer { fixture.cleanup() }
        let late = URL(fileURLWithPath: fixture.folder).appendingPathComponent("reports/late.md")
        TaskContextStateManager.interleaveForTesting = {
            try? FileManager.default.createDirectory(
                at: late.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try? "late".write(to: late, atomically: true, encoding: .utf8)
            let run = TaskRun(task: fixture.task)
            run.appendFileChange(Self.writeChange(late.path))
            fixture.container.mainContext.insert(run)
            try? fixture.container.mainContext.save()
        }
        defer { TaskContextStateManager.interleaveForTesting = nil }
        TaskOutputPathResolver.liveScanCountForTesting = 0
        TaskOutputPathResolver.liveLookupCountForTesting = 0

        await TaskContextStateManager.refreshLoadingOffMainActor(task: fixture.task)

        let state = try #require(TaskContextStateManager.load(taskFolder: fixture.folder))
        #expect(state.changedFiles.contains { $0.path.hasSuffix("reports/late.md") })
        #expect(TaskOutputPathResolver.liveScanCountForTesting == 0)
        #expect(TaskOutputPathResolver.liveLookupCountForTesting > 0)
    }

    /// The ordering the stamp guarantees for the observation: a save that
    /// lands after it — here `recordTurn`, having seen a newer folder — fails
    /// the stamp, so the refresh re-observes instead of putting its older
    /// view of the folder back over the newer one.
    @Test("A save after the observation makes the refresh observe again")
    func saveAfterObservationIsNotOverwrittenWithAnOlderFolder() async throws {
        let fixture = try makeFixture("older-folder")
        defer { fixture.cleanup() }
        let run = TaskRun(task: fixture.task)
        run.status = .completed
        run.setOutput("answer")
        run.completedAt = Date()
        fixture.container.mainContext.insert(run)
        try fixture.container.mainContext.save()
        let late = URL(fileURLWithPath: fixture.folder).appendingPathComponent("reports/after-observation.md")
        TaskContextStateManager.revalidationRetryCountForTesting = 0
        nonisolated(unsafe) var perturbed = false
        TaskContextStateManager.interleaveForTesting = {
            guard !perturbed else { return }
            perturbed = true
            try? FileManager.default.createDirectory(
                at: late.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try? "new".write(to: late, atomically: true, encoding: .utf8)
            TaskContextStateManager.recordTurn(task: fixture.task, run: run, message: "after the observation")
        }
        defer { TaskContextStateManager.interleaveForTesting = nil }

        await TaskContextStateManager.refreshLoadingOffMainActor(task: fixture.task)

        #expect(TaskContextStateManager.revalidationRetryCountForTesting == 1)
        let state = try #require(TaskContextStateManager.load(taskFolder: fixture.folder))
        #expect(state.turns.contains { $0.ask == "after the observation" })
        #expect(state.artifacts.contains { $0.path.hasSuffix("reports/after-observation.md") })
    }

    @Test("An observation taken under other roots is ignored, not trusted")
    func observationUnderOtherRootsIsIgnored() throws {
        let fixture = try makeFixture("other-roots")
        defer { fixture.cleanup() }
        try populateOutputs(fixture)
        let elsewhere = try #require(TaskOutputObservation.observe(
            taskFolder: fixture.root.appendingPathComponent("elsewhere").path,
            workspacePath: fixture.root.path,
            paths: []
        ))
        TaskOutputPathResolver.liveScanCountForTesting = 0

        let resolver = TaskOutputPathResolver(task: fixture.task, observation: elsewhere)

        #expect(resolver.discoveredFiles == TaskOutputDiscovery.files(in: fixture.folder))
        #expect(!resolver.discoveredFiles.isEmpty)
        #expect(TaskOutputPathResolver.liveScanCountForTesting == 1)
    }

    /// A superseded refresh must stop its walk, not finish it while the
    /// refresh replacing it starts its own: the walk polls per entry.
    @Test("A cancelled output walk stops at the next entry")
    func cancelledWalkStopsPromptly() throws {
        let fixture = try makeFixture("cancelled-walk")
        defer { fixture.cleanup() }
        try populateOutputs(fixture)
        var polls = 0

        let files = TaskGeneratedFiles.files(in: fixture.folder, fileManager: .default) {
            polls += 1
            return polls > 3
        }

        #expect(files == nil)
        #expect(polls == 4)
        // Opt-in: the plain form still returns everything.
        #expect(TaskGeneratedFiles.files(in: fixture.folder).count > 20)
    }

    @Test("An observation taken under a cancelled task comes back empty-handed")
    func observationUnderCancelledTaskIsNil() async throws {
        let fixture = try makeFixture("cancelled-observe")
        defer { fixture.cleanup() }
        try populateOutputs(fixture)
        let folder = fixture.folder
        let workspace = fixture.root.path

        let observed = await Task.detached { () -> Bool in
            withUnsafeCurrentTask { $0?.cancel() }
            return TaskOutputObservation.observe(taskFolder: folder, workspacePath: workspace, paths: []) != nil
        }.value

        #expect(observed == false)
    }

    /// Every kind of path the derive classifies: discovered outputs, nested
    /// ones, a generated-dependency tree, recorded changes inside the task
    /// folder, relative to the workspace and outside both, and artifacts that
    /// exist and that do not.
    // MARK: - Settlement

    /// Recording a turn derives the state and then builds the turn, and each
    /// used to scan the output folder for itself under the actor.
    @Test("Recording a turn scans the output folder once")
    func recordTurnScansOnce() throws {
        let fixture = try makeFixture("record-once")
        defer { fixture.cleanup() }
        try populateOutputs(fixture)
        let run = try latestRun(of: fixture)
        let folder: String = fixture.folder

        // Counted where the folder is walked, not in the resolver: a scan
        // that goes around the resolver is exactly what this guards against.
        TaskOutputDiscovery.countWalksForTesting(in: folder)
        defer { TaskOutputDiscovery.stopCountingWalksForTesting(in: folder) }
        #expect(TaskContextStateManager.recordTurn(task: fixture.task, run: run, message: "Write the reports"))
        #expect(TaskOutputDiscovery.walkCountForTesting(in: folder) == 1)
    }

    /// A settlement scans the folder once off the actor and records the turn
    /// from that. Counted, not timed, for the same reason as the apply above.
    @Test("Recording a turn from a prepared observation reads no folder under the actor")
    func recordTurnAnswersFromThePreparedObservation() async throws {
        let fixture = try makeFixture("record-observed")
        defer { fixture.cleanup() }
        let path = URL(fileURLWithPath: fixture.folder)
            .appendingPathComponent(TaskContextStateManager.jsonFileName)
        let seededBytes = try Data(contentsOf: path)
        try populateOutputs(fixture)
        let run = try latestRun(of: fixture)

        #expect(TaskContextStateManager.recordTurn(task: fixture.task, run: run, message: "Write the reports"))
        let expected = try #require(TaskContextStateManager.load(taskFolder: fixture.folder))

        try seededBytes.write(to: path)
        let prepared = await AgentRuntimeRunPersistence.prepareOutputs(for: fixture.task, run: run)
        let observation = try #require(prepared.observation)
        let folder: String = fixture.folder
        TaskOutputDiscovery.countWalksForTesting(in: folder)
        defer { TaskOutputDiscovery.stopCountingWalksForTesting(in: folder) }
        TaskOutputPathResolver.liveLookupCountForTesting = 0
        #expect(TaskContextStateManager.recordTurn(
            task: fixture.task, run: run, message: "Write the reports", outputObservation: observation))

        #expect(TaskOutputDiscovery.walkCountForTesting(in: folder) == 0, "the turn record rescanned the output folder")
        #expect(TaskOutputPathResolver.liveLookupCountForTesting == 0, "the turn record checked a path on the actor")
        var actual = try #require(TaskContextStateManager.load(taskFolder: fixture.folder))
        actual.updatedAt = expected.updatedAt
        #expect(actual == expected)
        #expect(actual.turns.last?.filesChanged.contains { $0.hasSuffix("reports/report_19.md") } == true)
        #expect(prepared.files.contains { $0.relativePath == "nested/deep/data.csv" })
    }

    /// A Stop cancels the task that finalizes the run; its outputs are still
    /// recorded durably, so they must come from a fresh walk all the same.
    @Test("Finalizing after a Stop still walks the folder fresh")
    func finalizingAfterAStopWalksFresh() async throws {
        let fixture = try makeFixture("final-after-stop")
        let folder: String = fixture.folder
        defer {
            TaskFolderInventory.shared.forget(folder)
            fixture.cleanup()
        }
        try populateOutputs(fixture)
        let bulk = URL(fileURLWithPath: folder).appendingPathComponent("bulk", isDirectory: true)
        try FileManager.default.createDirectory(at: bulk, withIntermediateDirectories: true)
        for index in 0..<TaskFolderInventory.shared.minimumWatchedFileCount {
            try Data("b".utf8).write(to: bulk.appendingPathComponent("f\(index).md"))
        }
        try Data("u".utf8).write(to: bulk.appendingPathComponent("unrecorded.md"))
        let run = try latestRun(of: fixture)
        func inventoryRead() -> [TaskGeneratedFileEntry] {
            TaskFolderInventory.shared.entries(in: folder, fileManager: .default, isCancelled: { false }) ?? []
        }
        _ = inventoryRead()
        _ = inventoryRead()
        #expect(TaskFolderInventory.shared.isWatchingForTesting(folder))
        // Past the window in which recent writes are re-read on every read.
        try await Task.sleep(for: .milliseconds(1_300))
        let kept = inventoryRead()
        // As an event FSEvents never delivered would leave it.
        TaskFolderInventory.shared.overwriteKeptListForTesting(folder, kept.filter { !$0.path.hasSuffix("bulk/unrecorded.md") })
        #expect(!inventoryRead().contains { $0.path.hasSuffix("bulk/unrecorded.md") }, "the kept list misses it")

        let task = fixture.task
        let prepared = await Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            return await AgentRuntimeRunPersistence.prepareOutputs(for: task, run: run)
        }.value
        #expect(prepared.files.contains { $0.relativePath == "bulk/unrecorded.md" })
    }

    /// The prompt lists the task folder. A file event FSEvents delivers late,
    /// or never, leaves the kept list wrong; the prompt must not see that.
    @Test("A missed file event cannot change the prompt")
    func missedEventCannotChangeThePrompt() async throws {
        let fixture = try makeFixture("prompt-missed-event")
        let folder: String = fixture.folder
        defer {
            TaskFolderInventory.shared.forget(folder)
            fixture.cleanup()
        }
        let bulk = URL(fileURLWithPath: folder).appendingPathComponent("bulk", isDirectory: true)
        try FileManager.default.createDirectory(at: bulk, withIntermediateDirectories: true)
        for index in 0..<TaskFolderInventory.shared.minimumWatchedFileCount {
            try Data("b".utf8).write(to: bulk.appendingPathComponent("f\(index).md"))
        }
        func inventoryRead() -> [TaskGeneratedFileEntry] {
            TaskFolderInventory.shared.entries(in: folder, fileManager: .default, isCancelled: { false }) ?? []
        }
        let report = URL(fileURLWithPath: folder).appendingPathComponent("final_report.md")
        try Data("r".utf8).write(to: report)
        _ = inventoryRead()
        _ = inventoryRead()
        #expect(TaskFolderInventory.shared.isWatchingForTesting(folder))
        // Past the window in which recent writes are re-read on every read.
        try await Task.sleep(for: .milliseconds(1_300))
        let kept = inventoryRead()
        #expect(kept.contains { $0.path.hasSuffix("/final_report.md") })
        // As an event FSEvents never delivered would leave it.
        TaskFolderInventory.shared.overwriteKeptListForTesting(folder, kept.filter { !$0.path.hasSuffix("/final_report.md") })
        #expect(!inventoryRead().contains { $0.path.hasSuffix("/final_report.md") }, "the kept list misses it")
        // The walk the send path takes (`TaskInputManifest.persistOffMainActor`).
        let walk = await TaskOutputDiscovery.freshWalk(of: folder)
        let task = fixture.task
        let prompt = TaskFolderInventory.whileReading(walk) { TaskContextStateManager.refreshedPromptContext(for: task) } ?? ""
        #expect(prompt.contains("final_report.md"))
    }

    /// The state file can remember a file that no run, artifact or scan still
    /// names, such as an output deleted since. The derive filters those too,
    /// so the observation has to cover them or each is a lookup on the actor.
    @Test("A prepared observation covers the paths the state file remembers")
    func preparedObservationCoversRememberedPaths() async throws {
        let fixture = try makeFixture("record-remembered")
        defer { fixture.cleanup() }
        try populateOutputs(fixture)
        let run = try latestRun(of: fixture)
        let deleted: String = URL(fileURLWithPath: fixture.folder).appendingPathComponent("reports/deleted.md").path
        var seeded = try #require(TaskContextStateManager.load(taskFolder: fixture.folder))
        seeded.filesChanged = [deleted, "docs/gone.md"]
        #expect(TaskContextStateManager.saveState(seeded, taskFolder: fixture.folder).didSave)

        let prepared = await AgentRuntimeRunPersistence.prepareOutputs(for: fixture.task, run: run)
        let observation = try #require(prepared.observation)
        TaskOutputPathResolver.liveScanCountForTesting = 0
        TaskOutputPathResolver.liveLookupCountForTesting = 0
        #expect(TaskContextStateManager.recordTurn(
            task: fixture.task, run: run, message: "Write the reports", outputObservation: observation))

        #expect(TaskOutputPathResolver.liveScanCountForTesting == 0, "the turn record rescanned the output folder")
        #expect(TaskOutputPathResolver.liveLookupCountForTesting == 0, "a remembered path was checked on the actor")
        let state = try #require(TaskContextStateManager.load(taskFolder: fixture.folder))
        #expect(state.filesChanged.contains(deleted))
    }

    @Test("A task deleted while its folder is walked for finalization is read no further")
    func preparationStopsForADeletedTask() async throws {
        let fixture = try makeFixture("prepare-deleted")
        defer { fixture.cleanup() }
        try populateOutputs(fixture)
        let run = try latestRun(of: fixture)
        let context = try #require(fixture.task.modelContext)
        context.delete(fixture.task)

        let prepared = await AgentRuntimeRunPersistence.prepareOutputs(for: fixture.task, run: run)

        #expect(prepared.files.isEmpty, "no files are handed back to record on a deleted task")
        #expect(prepared.observation == nil)
    }

    @Test("A run deleted while its folder is walked for finalization is read no further")
    func preparationStopsForADeletedRun() async throws {
        let fixture = try makeFixture("prepare-deleted-run")
        defer { fixture.cleanup() }
        try populateOutputs(fixture)
        let run = try latestRun(of: fixture)
        let context = try #require(run.modelContext)
        context.delete(run)

        let prepared = await AgentRuntimeRunPersistence.prepareOutputs(for: fixture.task, run: run)

        #expect(prepared.files.isEmpty, "no files are handed back to record on a deleted run")
    }

    /// Recording the turn moves a legacy `tasks/<id>` folder to its current
    /// place. Scanned before that move, the files would be named where they
    /// no longer are by the time finalization persists them.
    @Test("A legacy task folder is moved before it is scanned")
    func preparationMovesALegacyFolderFirst() async throws {
        let fixture = try makeFixture("prepare-legacy")
        defer { fixture.cleanup() }
        try populateOutputs(fixture)
        let run = try latestRun(of: fixture)
        let canonical: String = fixture.folder
        let legacy: String = WorkspaceFileLayout.legacyTaskFolder(
            workspacePath: fixture.root.path, taskID: fixture.task.id)
        let legacyRoot: String = (legacy as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(atPath: legacyRoot, withIntermediateDirectories: true)
        try FileManager.default.moveItem(atPath: canonical, toPath: legacy)
        #expect(fixture.folder == legacy)

        let prepared = await AgentRuntimeRunPersistence.prepareOutputs(for: fixture.task, run: run)

        #expect(fixture.folder == canonical)
        #expect(prepared.taskFolder == canonical)
        #expect(prepared.files.contains { $0.relativePath == "nested/deep/data.csv" })
        #expect(prepared.files.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
    }

    /// A prepared scan holds absolute paths, so it describes the task only
    /// while the task's folder is the one that was scanned.
    @Test("Finalization rescans when its prepared scan is of another folder")
    func finalizationDiscardsAPreparationOfAnotherFolder() async throws {
        let fixture = try makeFixture("finalize-moved")
        defer { fixture.cleanup() }
        try populateOutputs(fixture)
        let run = try latestRun(of: fixture)
        fixture.task.status = .completed
        var prepared = await AgentRuntimeRunPersistence.prepareOutputs(for: fixture.task, run: run)
        prepared.taskFolder = fixture.root.appendingPathComponent("elsewhere").path
        let folder: String = fixture.folder

        TaskOutputDiscovery.countWalksForTesting(in: folder)
        defer { TaskOutputDiscovery.stopCountingWalksForTesting(in: folder) }
        let saved = await AgentRuntimeRunPersistence.finalizeAndPersist(
            task: fixture.task,
            run: run,
            modelContext: fixture.container.mainContext,
            phase: "run",
            preparedOutputs: prepared,
            autoExport: false
        )

        #expect(saved)
        #expect(TaskOutputDiscovery.walkCountForTesting(in: folder) == 1, "finalization kept a scan of another folder")
    }

    /// Another refresh can save the state while the scan is away, from a
    /// newer view of the folder. Deriving from the scan would put the older
    /// view back over it, so the observation is dropped and the derive is
    /// live, as it was before there was one.
    @Test("A state file saved during the scan drops the observation")
    func preparationDropsItsObservationWhenTheStateFileMoved() async throws {
        let fixture = try makeFixture("prepare-superseded")
        defer { fixture.cleanup() }
        try populateOutputs(fixture)
        let run = try latestRun(of: fixture)
        let folder: String = fixture.folder
        AgentRuntimeRunPersistence.afterOutputScanForTesting = { scanned in
            guard scanned == folder, var state = TaskContextStateManager.load(taskFolder: folder) else { return }
            state.filesChanged.append("saved-by-another-refresh.md")
            _ = TaskContextStateManager.saveState(state, taskFolder: folder)
        }
        defer { AgentRuntimeRunPersistence.afterOutputScanForTesting = nil }

        let superseded = await AgentRuntimeRunPersistence.prepareOutputs(for: fixture.task, run: run)
        #expect(superseded.observation == nil)
        #expect(superseded.files.contains { $0.relativePath == "nested/deep/data.csv" })

        AgentRuntimeRunPersistence.afterOutputScanForTesting = nil
        let undisturbed = await AgentRuntimeRunPersistence.prepareOutputs(for: fixture.task, run: run)
        #expect(undisturbed.observation != nil)
    }

    /// With the observation dropped as stale, the turn record derives again.
    /// That derive must read a real walk too (one taken after the newer
    /// state), never the kept list a missed file event left wrong.
    @Test("A dropped observation records from a real walk, not the kept list")
    func droppedObservationRecordsFromTheWalk() async throws {
        let fixture = try makeFixture("dropped-observation-missed-event")
        let folder: String = fixture.folder
        defer {
            AgentRuntimeRunPersistence.afterOutputScanForTesting = nil
            TaskFolderInventory.shared.forget(folder)
            fixture.cleanup()
        }
        try populateOutputs(fixture)
        let run = try latestRun(of: fixture)
        let bulk = URL(fileURLWithPath: folder).appendingPathComponent("bulk", isDirectory: true)
        try FileManager.default.createDirectory(at: bulk, withIntermediateDirectories: true)
        for index in 0..<TaskFolderInventory.shared.minimumWatchedFileCount {
            try Data("b".utf8).write(to: bulk.appendingPathComponent("f\(index).md"))
        }
        try Data("r".utf8).write(to: URL(fileURLWithPath: folder).appendingPathComponent("final_report.md"))
        func inventoryRead() -> [TaskGeneratedFileEntry] {
            TaskFolderInventory.shared.entries(in: folder, fileManager: .default, isCancelled: { false }) ?? []
        }
        _ = inventoryRead()
        _ = inventoryRead()
        #expect(TaskFolderInventory.shared.isWatchingForTesting(folder))
        try await Task.sleep(for: .milliseconds(1_300))
        AgentRuntimeRunPersistence.afterOutputScanForTesting = { scanned in
            guard scanned == folder, let state = TaskContextStateManager.load(taskFolder: folder) else { return }
            // Written after the scan, as the refresh that saved the state saw.
            try? Data("l".utf8).write(to: URL(fileURLWithPath: folder).appendingPathComponent("late_output.md"))
            _ = TaskContextStateManager.saveState(state, taskFolder: folder)
        }

        let prepared = await AgentRuntimeRunPersistence.prepareOutputs(for: fixture.task, run: run)
        #expect(prepared.observation == nil)
        // After the scan, before anything reads the fallback.
        try Data("l".utf8).write(to: URL(fileURLWithPath: folder).appendingPathComponent("later_still.md"))
        // The state file's own events come and go, and the paths they name
        // settle (until then each read re-reads them); then the report's
        // event is missed.
        for _ in 0..<40 where TaskFolderInventory.shared.unsettledCountForTesting(folder) != 0 {
            _ = inventoryRead()
            try await Task.sleep(for: .milliseconds(250))
        }
        TaskFolderInventory.shared.overwriteKeptListForTesting(
            folder, inventoryRead().filter { !$0.path.hasSuffix("/final_report.md") })
        #expect(!inventoryRead().contains { $0.path.hasSuffix("/final_report.md") }, "the kept list misses it")
        func listsReport(_ files: [TaskOutputDiscoveredFile]) -> Bool { files.contains { $0.relativePath == "final_report.md" } }
        #expect(!listsReport(TaskOutputDiscovery.files(in: folder)))
        #expect(prepared.reading { listsReport(TaskOutputDiscovery.files(in: folder)) })
        #expect(prepared.reading { TaskOutputDiscovery.files(in: folder).contains { $0.relativePath == "late_output.md" } },
            "the fallback reads a walk older than the state it replaces")
        #expect(prepared.reading { TaskOutputDiscovery.files(in: folder).contains { $0.relativePath == "later_still.md" } },
            "the fallback walked before it was read")
        let task = fixture.task
        #expect(prepared.reading {
            AgentRuntimeRunPersistence.recordSessionTurn(task: task, run: run, message: "Write the report",
                outputObservation: prepared.observation)
        })
        let saved = try String(contentsOfFile: (folder as NSString).appendingPathComponent("current_state.json"), encoding: .utf8)
        #expect(saved.contains("final_report.md"))
    }

    /// A state saved while the folder is walked can describe a newer folder
    /// than the walk, so it counts as moved, as one saved during the scan does.
    @Test("A state file saved during the folder walk drops the observation")
    func stateSavedDuringTheWalkDropsTheObservation() async throws {
        let fixture = try makeFixture("walk-superseded")
        defer {
            AgentRuntimeRunPersistence.afterFolderWalkForTesting = nil
            fixture.cleanup()
        }
        try populateOutputs(fixture)
        let run = try latestRun(of: fixture)
        let folder: String = fixture.folder
        AgentRuntimeRunPersistence.afterFolderWalkForTesting = { walked in
            guard walked == folder, var state = TaskContextStateManager.load(taskFolder: folder) else { return }
            state.filesChanged.append("saved-during-the-walk.md")
            _ = TaskContextStateManager.saveState(state, taskFolder: folder)
        }

        let prepared = await AgentRuntimeRunPersistence.prepareOutputs(for: fixture.task, run: run)
        #expect(prepared.observation == nil)
    }

    /// The handoff and the checkpoint each refresh the context while a run is
    /// finalized. Handed the settlement's observation, neither goes back to
    /// the folder.
    @Test("Finalization refreshes the context without scanning under the actor")
    func finalizationAnswersFromThePreparedObservation() async throws {
        let fixture = try makeFixture("finalize-observed")
        defer { fixture.cleanup() }
        try populateOutputs(fixture)
        let run = try latestRun(of: fixture)
        fixture.task.status = .completed

        let prepared = await AgentRuntimeRunPersistence.prepareOutputs(for: fixture.task, run: run)
        TaskOutputPathResolver.liveScanCountForTesting = 0
        let saved = await AgentRuntimeRunPersistence.finalizeAndPersist(
            task: fixture.task,
            run: run,
            modelContext: fixture.container.mainContext,
            phase: "run",
            preparedOutputs: prepared,
            autoExport: false
        )

        #expect(saved)
        #expect(TaskOutputPathResolver.liveScanCountForTesting == 0, "finalization rescanned the output folder")
        let expected: Set<String> = [TaskHandoffEventTypes.created, TaskMissionEventTypes.checkpointCreated]
        let events: [TaskEvent] = TaskHistoryRead.events(for: fixture.task, ofTypes: expected)
        let recorded: Set<String> = Set(events.map(\.type))
        #expect(recorded == expected)
        let state = try #require(TaskContextStateManager.load(taskFolder: fixture.folder))
        #expect(state.artifacts.contains { $0.path.hasSuffix("nested/deep/data.csv") && !$0.isStale })
    }

    /// Without a prepared observation finalization takes its own, as before.
    @Test("Finalization on its own still observes the folder off the actor")
    func finalizationPreparesItsOwnObservation() async throws {
        let fixture = try makeFixture("finalize-alone")
        defer { fixture.cleanup() }
        try populateOutputs(fixture)
        let run = try latestRun(of: fixture)
        fixture.task.status = .completed

        TaskOutputPathResolver.liveScanCountForTesting = 0
        let saved = await AgentRuntimeRunPersistence.finalizeAndPersist(
            task: fixture.task,
            run: run,
            modelContext: fixture.container.mainContext,
            phase: "run",
            autoExport: false
        )

        #expect(saved)
        #expect(TaskOutputPathResolver.liveScanCountForTesting == 0)
    }

    private func latestRun(of fixture: Fixture) throws -> TaskRun {
        try #require(fixture.task.runs.max { $0.startedAt < $1.startedAt })
    }

    private func populateOutputs(_ fixture: Fixture) throws {
        let folder = URL(fileURLWithPath: fixture.folder)
        let files = (0..<20).map { "reports/report_\($0).md" } + ["nested/deep/data.csv", ".venv/lib/site.py"]
        for relative in files {
            let url = folder.appendingPathComponent(relative)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try relative.write(to: url, atomically: true, encoding: .utf8)
        }
        let source = fixture.root.appendingPathComponent("src/app.swift")
        try FileManager.default.createDirectory(at: source.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "app".write(to: source, atomically: true, encoding: .utf8)

        let context = fixture.container.mainContext
        let run = TaskRun(task: fixture.task)
        run.status = .completed
        run.completedAt = Date()
        for path in [folder.appendingPathComponent("reports/report_19.md").path, "src/app.swift", "/outside/elsewhere.txt"] {
            run.appendFileChange(Self.writeChange(path))
        }
        context.insert(run)
        context.insert(Artifact(task: fixture.task, type: "csv", path: folder.appendingPathComponent("nested/deep/data.csv").path))
        context.insert(Artifact(task: fixture.task, type: "markdown", path: folder.appendingPathComponent("reports/missing.md").path))
        context.insert(Artifact(task: fixture.task, type: "swift", path: "src/app.swift"))
        try context.save()
    }

    private static func writeChange(_ path: String) -> StoredFileChange {
        StoredFileChange(
            path: path,
            changeType: StoredFileChangeKind.write.rawValue,
            content: nil,
            oldString: nil,
            newString: nil,
            timestamp: Date()
        )
    }

    nonisolated private static func corruptCopies(in folder: String) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? [])
            .filter { $0.contains(".corrupt-") }
    }

    private func modificationDate(of url: URL) throws -> Date {
        let values = try url.resourceValues(forKeys: [.contentModificationDateKey])
        return try #require(values.contentModificationDate)
    }

    private func makeFixture(_ suffix: String) throws -> Fixture {
        // Objective assessments are only carried across a refresh with drift
        // detection on; the seeded state in the equivalence test depends on it.
        let defaults = UserDefaults.standard
        let driftKey = AppStorageKeys.objectiveDriftDetectionEnabled
        let originalDrift = defaults.object(forKey: driftKey) as? Bool
        defaults.set(true, forKey: driftKey)
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("astra-offmain-refresh-\(suffix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let configuration = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(
            for: ASTRASchema.current,
            migrationPlan: ASTRAMigrationPlan.self,
            configurations: [configuration]
        )
        let context = container.mainContext
        let workspace = Workspace(name: "Off-main refresh", primaryPath: root.path)
        let task = AgentTask(title: "Off-main refresh", goal: "Original goal", workspace: workspace)
        context.insert(workspace)
        context.insert(task)
        try context.save()
        // Establishes the task folder and its initial `current_state.json`, so
        // tests start from a task that already has durable state.
        TaskContextStateManager.refresh(task: task)
        return Fixture(root: root, container: container, task: task, restoreDrift: {
            if let originalDrift {
                defaults.set(originalDrift, forKey: driftKey)
            } else {
                defaults.removeObject(forKey: driftKey)
            }
        })
    }

    private struct Fixture {
        let root: URL
        /// Retained for the fixture's lifetime: letting the container go
        /// deallocates the store out from under the task.
        let container: ModelContainer
        let task: AgentTask
        let restoreDrift: () -> Void

        var folder: String {
            TaskWorkspaceAccess(task: task).taskFolder
        }

        func cleanup() {
            restoreDrift()
            try? FileManager.default.removeItem(at: root)
            _ = container
        }
    }
}
