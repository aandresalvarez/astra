import Foundation
import SwiftData
import Testing
import ASTRACore
import ASTRAModels
@testable import ASTRAPersistence
@testable import ASTRA

/// `TaskMainView` shows the recovery block from a projection of the owner
/// journal that is read off the main actor, so `body` opens no receipt. These
/// pin that the projection gives the answers the journal gives, that it reads
/// nothing once in memory, and that it hears about every change it depends on.
@Suite("The recovery dock reads a projection of the owner journal", .serialized)
@MainActor
struct RuntimeRecoveryJournalProjectionTests {
    enum Scenario: String, CaseIterable, CustomTestStringConvertible {
        /// A long task: the current receipt is a settled turn that retains
        /// one earlier receipt per turn. The case the main thread paid for.
        case settledHistory
        /// A follow-up admitted but never launched, continuing a settled turn.
        case unlaunchedPreparation
        /// A stop whose tools were never confirmed stopped.
        case unverifiedStop
        /// A launch a provider-resource block refused; a switch may retry it.
        case providerBlock
        var testDescription: String { rawValue }
    }

    private struct Expectation {
        let blockedMessage: (String?) -> Bool
        let retryableBlockedRun: Bool
    }

    @Test("The projection gives the journal's answers and reads no receipt once in memory", arguments: Scenario.allCases)
    func projectionReadsNothingOnceInMemory(_ scenario: Scenario) throws {
        let h = try HeadlessChatHarness(persistentStore: true); defer { h.cleanup() }
        let (task, expectation) = try install(scenario, h: h)

        let snapshot = RuntimeExecutionOwnerJournalSnapshot.read(task: task, context: h.context)
        let projected = RuntimeRecoveryPresentation.projection(task: task, context: h.context, journal: snapshot)
        #expect(expectation.blockedMessage(projected.blockedMessage), "\(String(describing: projected.blockedMessage))")
        #expect((projected.retryableBlockedRun != nil) == expectation.retryableBlockedRun)
        // The same rules asked of the store on disk give the same answers.
        #expect(projected.blockedMessage == RuntimeRecoveryPresentation.blockedMessage(task: task, context: h.context))
        #expect(projected.retryableBlockedRun?.id
            == RuntimeProviderResourceRegistry.retryableBlockedRun(task: task, context: h.context)?.id)
        let record = try #require(try RuntimeExecutionOwner.existing(task: task, context: h.context))
        #expect(try RuntimeExecutionOwner.existing(task: task, context: h.context, journal: snapshot) == record)
        for journal in [nil, snapshot] as [(any RuntimeExecutionOwnerJournalSource)?] {
            #expect(RuntimeCompletedUserTurnContinuation.hasSettledTurn(record, task: task, context: h.context, journal: journal)
                == (scenario == .settledHistory))
            #expect(RuntimeCompletedUserTurnContinuation.hasUnlaunchedPreparation(record, task: task, context: h.context, journal: journal)
                == (scenario == .unlaunchedPreparation))
        }

        // Take the journal away. Read now, it answers differently, so an
        // evaluation that still opened a receipt could not give the same answer.
        let root = RuntimeExecutionOwner.store(in: h.context).root
        let aside = root.deletingLastPathComponent().appendingPathComponent("runtime-owners-aside-\(UUID().uuidString)")
        try FileManager.default.moveItem(at: root, to: aside)
        defer { try? FileManager.default.moveItem(at: aside, to: root) }
        let reread = RuntimeRecoveryPresentation.projection(task: task, context: h.context,
            journal: .read(task: task, context: h.context))
        #expect(reread != projected)
        #expect(RuntimeRecoveryPresentation.projection(task: task, context: h.context, journal: snapshot) == projected)
        if scenario == .settledHistory {
            #expect(!RuntimeCompletedUserTurnContinuation.hasSettledTurn(record, task: task, context: h.context))
            #expect(RuntimeCompletedUserTurnContinuation.hasSettledTurn(record, task: task, context: h.context, journal: snapshot))
        }
    }

    @Test("A question the snapshot was not read for fails closed instead of reading the disk")
    func unreadQuestionsFailClosed() throws {
        let h = try HeadlessChatHarness(persistentStore: true); defer { h.cleanup() }
        let (task, _) = try install(.settledHistory, h: h)
        let snapshot = RuntimeExecutionOwnerJournalSnapshot.read(task: task, context: h.context)
        let record = try #require(try snapshot.receipt(taskID: task.id, taskOwnerID: task.persistentModelID))
        #expect(try snapshot.retainedReceipts(of: record).count == 4)
        // The state is not part of a receipt's history: a reconciled copy is found.
        var reconciled = record
        reconciled.state = .stopped
        #expect(try snapshot.retainedReceipts(of: reconciled).count == 4)
        var other = record
        other.executionID = UUID()
        #expect(throws: RuntimeExecutionOwnerStore.Failure.self) { try snapshot.retainedReceipts(of: other) }
        #expect(throws: RuntimeExecutionOwnerStore.Failure.self) {
            try snapshot.receipt(taskID: UUID(), taskOwnerID: task.persistentModelID)
        }
    }

    @Test("Every journal write and every change of owner here names its task")
    func journalChangesAreAnnounced() throws {
        let h = try HeadlessChatHarness(persistentStore: true); defer { h.cleanup() }
        let task = h.makeTask(runtime: .claudeCode, goal: "Synthetic", model: "test")
        try h.context.save()
        let changes = JournalChangeRecorder(taskID: task.id)

        let owner = try #require(RuntimeExecutionOwner.acquire(task: task, context: h.context, maxRunSeconds: 60))
        let afterAcquire = changes.count
        #expect(afterAcquire >= 2, "the saved receipt, then the owner set")
        owner.finish()
        #expect(changes.count > afterAcquire)

        let store = RuntimeExecutionOwner.store(in: h.context)
        let record = try #require(try RuntimeExecutionOwner.existing(task: task, context: h.context))
        let beforeWrite = changes.count
        try store.acquire(taskID: task.id, taskOwnerID: task.persistentModelID).save(record)
        #expect(changes.count == beforeWrite + 1)
        try store.retain(record)
        #expect(changes.count == beforeWrite + 2)
        // Another task's journal is not this one's.
        let other = h.makeTask(runtime: .claudeCode, goal: "Other", model: "test")
        try h.context.save()
        RuntimeExecutionOwner.acquire(task: other, context: h.context, maxRunSeconds: 60)?.finish()
        #expect(changes.count == beforeWrite + 2)
    }

    @Test("Saving this task's runs or turn requests moves the refresh key; other rows do not")
    func refreshFollowsRunsAndRequests() throws {
        let h = try HeadlessChatHarness(persistentStore: true); defer { h.cleanup() }
        let task = h.makeTask(runtime: .claudeCode, goal: "Synthetic", model: "test")
        let other = h.makeTask(runtime: .claudeCode, goal: "Other", model: "test")
        try h.context.save()
        func moves() -> Bool {
            TaskRecoveryJournalRefresh.savesRecoveryInputs(in: h.context, taskID: task.id, ownerID: task.persistentModelID)
        }
        #expect(!moves())
        h.context.insert(TaskRun(task: other))
        #expect(!moves())
        try h.context.save()

        let run = TaskRun(task: task)
        h.context.insert(run)
        #expect(moves())
        try h.context.save()
        #expect(!moves())
        run.status = .failed
        #expect(moves())
        try h.context.save()

        let submission = try ExecutionRequestSubmissionService.submitFollowUp(message: "Next", for: task, into: h.context).get()
        try h.context.save()
        let request = try #require(try TaskTurnRequestRepository.request(id: submission.requestID, in: h.context))
        #expect(!moves())
        _ = TaskTurnRequestStateMachine.transition(request, to: .cancelled, terminalReason: "cancelled_by_user")
        #expect(moves())
    }

    @Test("A receipt naming another app process's live process keeps the dock re-reading until that process exits")
    func foreignLiveProcessKeepsRereading() throws {
        let h = try HeadlessChatHarness(persistentStore: true); defer { h.cleanup() }
        // The test runner's parent outlives this test and is no process of this app's.
        let live = try #require(RuntimeProcessIdentity.read(getppid()))
        let here = try #require(RuntimeProcessIdentity.read(ProcessInfo.processInfo.processIdentifier))
        let task = h.makeTask(runtime: .claudeCode, goal: "Elsewhere", model: "test")
        task.status = .failed
        let run = TaskRun(task: task); run.status = .failed; h.context.insert(run)
        try h.context.save()
        let lease = try RuntimeExecutionOwner.store(in: h.context).acquire(taskID: task.id, taskOwnerID: task.persistentModelID)
        func install(_ state: RuntimeExecutionOwnerRecord.State, app: RuntimeProcessIdentity, provider: RuntimeProcessIdentity?)
            throws -> (awaits: Bool, message: String?) {
            var record = RuntimeExecutionOwnerRecord(taskID: task.id, ownerID: UUID(), executionID: UUID(), runID: run.id,
                appProcess: app, providerProcess: provider, runtime: task.resolvedRuntimeID.rawValue, sessionID: nil,
                state: state, limits: Self.limits, stopProof: nil, resourceClaims: [], updatedAt: Date())
            record.taskOwnerID = task.persistentModelID
            try lease.save(record)
            let snapshot = RuntimeExecutionOwnerJournalSnapshot.read(task: task, context: h.context)
            return (snapshot.awaitsForeignProcessExit,
                    RuntimeRecoveryPresentation.projection(task: task, context: h.context, journal: snapshot).blockedMessage)
        }

        // Another app process is still preparing: blocked. Its exit, which
        // writes nothing, makes the preparation recoverable.
        let preparing = try install(.preparing, app: live, provider: nil)
        #expect(preparing.awaits)
        #expect(preparing.message?.contains("cannot confirm") == true, "\(String(describing: preparing.message))")
        let abandoned = try install(.preparing, app: Self.dead, provider: nil)
        #expect(!abandoned.awaits)
        #expect(abandoned.message == nil, "\(String(describing: abandoned.message))")
        // A provider another app process launched is still running.
        let running = try install(.launching, app: Self.dead, provider: live)
        #expect(running.awaits)
        #expect(running.message?.contains("still running") == true, "\(String(describing: running.message))")
        #expect(try !install(.launching, app: Self.dead, provider: Self.dead).awaits)
        // This app process announces its own changes, so its receipts never wait.
        #expect(try !install(.launching, app: here, provider: live).awaits)
    }

    @Test("The refresh reads again while the answer waits on another process, and stops when cancelled")
    func refreshRereadsWhileWaiting() async {
        var answers = [true, true, false]
        var reads = 0
        await TaskRecoveryJournalRefresh.refresh(every: .milliseconds(1)) {
            reads += 1
            return answers.removeFirst()
        }
        #expect(reads == 3)

        // Cancelled before its first wait ends: one read, then no more. A
        // bound keeps a refresh that ignored cancellation from spinning forever.
        let superseded = Task { @MainActor in
            var reads = 0
            await TaskRecoveryJournalRefresh.refresh(every: .seconds(3600)) {
                reads += 1
                return reads < 100
            }
            return reads
        }
        superseded.cancel()
        #expect(await superseded.value == 1)
    }

    @Test("TaskMainView's body reads the projection; only its refresh reads the journal, off the main actor")
    func bodyReadsNoReceipt() throws {
        let taskMainView = try sourceFile("Astra/Views/TaskMainView.swift")
        let refresh = try sourceFile("Astra/Views/TaskMainViewRecoveryJournal.swift")
        // Every way the view could reach a receipt itself.
        let journalReads = [
            "RuntimeRecoveryPresentation.blockedMessage(", "retryableBlockedRun(", "RuntimeExecutionOwner.",
            "RuntimeTaskOwnerJournal.", "RuntimeExecutionOwnerStore", "RuntimeCompletedUserTurnContinuation.",
            "retainedExecutions(", "retainedReceipts(", "for: task, context: modelContext, latestRun",
            "JournalSnapshot.read(", ".read(task:"
        ]
        let dock = try code(in: taskMainView, from: "private var taskDecisionDockPresentation: TaskDecisionDockPresentation? {",
                            to: "private var taskDecisionArtifactPaths: [String] {")
        #expect(dock.contains("recoveryJournalProjection.blockedMessage"))
        #expect(dock.contains("retryableBlockedRun: recoveryJournalProjection.retryableBlockedRun"))
        for read in journalReads {
            #expect(!dock.contains(read), "taskDecisionDockPresentation reads the journal again: \(read)")
        }
        // Anywhere else in the view's own files, the only read is the
        // refresh's request, and it runs in a detached task.
        let views = try FileManager.default.contentsOfDirectory(atPath: repositoryRoot().appendingPathComponent("Astra/Views").path)
            .filter { $0.hasPrefix("TaskMainView") && $0.hasSuffix(".swift") }
        #expect(views.contains("TaskMainViewRecoveryJournal.swift"))
        for name in views {
            let text = try code(in: sourceFile("Astra/Views/" + name), from: "import", to: nil)
            for read in journalReads {
                #expect(!text.contains(read), "\(name) reads the journal: \(read)")
            }
        }
        let recompute = try code(in: refresh, from: "func recomputeRecoveryJournalProjection() async -> Bool {",
                                 to: "private func applyRecoveryJournalProjection(")
        // One read, through the `nonisolated async` loader, before the rules run.
        let load = try #require(recompute.range(of: "await RuntimeExecutionOwnerJournalSnapshot.Request(task: task, context: modelContext).loaded()"))
        #expect(!recompute.contains(".read("))
        let evaluation = try #require(recompute.range(of: "RuntimeRecoveryPresentation.projection(task: task, context: modelContext, journal: journal)"))
        #expect(load.upperBound < evaluation.lowerBound)
        // The answer says whether to read again, and the refresh loops on it.
        #expect(recompute.contains("return journal.awaitsForeignProcessExit"))
        #expect(refresh.contains("await Self.refresh(every: Self.foreignProcessRecheckInterval, recompute)"))
        let snapshotSource = try sourceFile("Astra/Services/Runtime/RuntimeExecutionOwnerJournalSnapshot.swift")
        let loader = try code(in: snapshotSource, from: "nonisolated func loaded() async -> RuntimeExecutionOwnerJournalSnapshot? {", to: nil)
        let cancellation = try #require(loader.range(of: "guard !Task.isCancelled"))
        let read = try #require(loader.range(of: "return read()"))
        #expect(cancellation.lowerBound < read.lowerBound)
    }

    // MARK: - Fixtures

    private func install(_ scenario: Scenario, h: HeadlessChatHarness) throws -> (AgentTask, Expectation) {
        switch scenario {
        case .settledHistory:
            let task = h.makeTask(runtime: .claudeCode, goal: "Long task", model: "test")
            try settledHistory(task, context: h.context, turns: 5)
            return (task, .init(blockedMessage: { $0 == nil }, retryableBlockedRun: false))
        case .unlaunchedPreparation:
            let task = h.makeTask(runtime: .claudeCode, goal: "Follow-up", model: "test")
            try settledHistory(task, context: h.context, turns: 1)
            let submission = try ExecutionRequestSubmissionService.submitFollowUp(message: "A new instruction", for: task, into: h.context).get()
            let request = try #require(try TaskTurnRequestRepository.request(id: submission.requestID, in: h.context))
            let owner = try #require(RuntimeExecutionOwner.acquire(task: task, context: h.context, maxRunSeconds: 45, userRequest: request))
            owner.finish()
            try h.context.save()
            return (task, .init(blockedMessage: { $0 == nil }, retryableBlockedRun: false))
        case .unverifiedStop:
            let task = h.makeTask(runtime: .claudeCode, goal: "Unverified", model: "test")
            task.status = .failed
            let run = TaskRun(task: task); run.status = .failed; h.context.insert(run)
            try RuntimeRecoveryTestReceipt.install(task: task, run: run, context: h.context, toolsStopped: false)
            try h.context.save()
            return (task, .init(blockedMessage: { $0?.contains("cannot confirm") == true }, retryableBlockedRun: false))
        case .providerBlock:
            let task = h.makeTask(runtime: .antigravityCLI, goal: "Blocked", model: "test")
            task.status = .pendingUser
            let run = TaskRun(task: task)
            run.runtimeID = AgentRuntimeID.antigravityCLI.rawValue
            run.status = .failed
            run.stopReason = RuntimeProviderResourceRegistry.Block.stopReason
            h.context.insert(run)
            h.context.insert(TaskEvent(task: task, type: "error", payload: "Another task holds the provider.", run: run))
            try h.context.save()
            var receipt = RuntimeExecutionOwnerRecord(taskID: task.id, ownerID: UUID(), executionID: UUID(), runID: run.id,
                appProcess: Self.dead, providerProcess: nil, runtime: AgentRuntimeID.antigravityCLI.rawValue, sessionID: nil,
                state: .notStarted, limits: Self.limits, stopProof: nil, resourceClaims: [], updatedAt: Date())
            receipt.providerLaunchCount = 0
            receipt.taskOwnerID = task.persistentModelID
            try RuntimeExecutionOwner.store(in: h.context)
                .acquire(taskID: task.id, taskOwnerID: task.persistentModelID).save(receipt)
            return (task, .init(blockedMessage: { $0 == "Another task holds the provider." }, retryableBlockedRun: true))
        }
    }

    private static let dead = RuntimeProcessIdentity(pid: Int32.max, startedSeconds: 1, startedMicroseconds: 1)
    private static let limits = RuntimeRecoveryLimits(tokenCeiling: 10_000, turnsRemaining: 4, secondsRemaining: 60,
                                                      tokensSpent: 400, costSpent: 0.1)

    /// `turns` settled turns under one owner, each retaining the one before,
    /// as continuing a task turn after turn leaves them. Their tools are not
    /// confirmed stopped, so no receipt is replaceable: only the settled-turn
    /// rule clears the block, and it reads the whole history. The runs end
    /// after this app started, so a missing receipt is not excused as legacy.
    @discardableResult
    private func settledHistory(_ task: AgentTask, context: ModelContext, turns: Int) throws -> RuntimeExecutionOwnerRecord {
        try context.save()
        let store = RuntimeExecutionOwner.store(in: context)
        // Admission retains under the task's lease, which creates the journal folder.
        let lease = try store.acquire(taskID: task.id, taskOwnerID: task.persistentModelID)
        let ownerID = UUID()
        let start = Date()
        var previous: RuntimeExecutionOwnerRecord?
        for turn in 0..<turns {
            let run = TaskRun(task: task)
            run.startedAt = start.addingTimeInterval(Double(turn))
            run.status = .completed; run.typedStopReason = .completed
            run.completedAt = run.startedAt.addingTimeInterval(0.5)
            run.executionEnvironmentSnapshotJSON = ExecutionEnvironmentStore.encodeSnapshot(.host)
            context.insert(run)
            let executionID = UUID()
            var receipt = RuntimeExecutionOwnerRecord(taskID: task.id, ownerID: ownerID, executionID: executionID, runID: run.id,
                appProcess: Self.dead, providerProcess: Self.dead, runtime: task.resolvedRuntimeID.rawValue, sessionID: nil,
                state: .finished, limits: Self.limits,
                stopProof: .init(executionID: executionID, process: Self.dead, reaped: true, processGroupEmpty: true,
                                 toolsStopped: false, remoteWorkExcluded: true, capturedAt: Date()),
                resourceClaims: [], updatedAt: Date())
            receipt.taskOwnerID = task.persistentModelID
            receipt.settlementInProgress = false
            receipt.settlementLocalWorkStopped = true
            receipt.settlementToolsStopped = true
            if let previous {
                try store.retain(previous)
                receipt.retainedExecutionHead = previous.executionID
                receipt.inheritedToolUncertainty = true
            }
            previous = receipt
        }
        task.status = .completed
        let current = try #require(previous)
        try lease.save(current)
        try context.save()
        return current
    }

    private func repositoryRoot() -> URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    }

    private func sourceFile(_ relativePath: String) throws -> String {
        try String(contentsOf: repositoryRoot().appendingPathComponent(relativePath), encoding: .utf8)
    }

    /// The text from `from` up to `to` (or the end), with comment lines dropped
    /// so prose about a forbidden call cannot trip the scan.
    private func code(in source: String, from: String, to: String?) throws -> String {
        let start = try #require(source.range(of: from))
        let rest = source[start.lowerBound...]
        let end = try to.map { try #require(rest.range(of: $0)).lowerBound } ?? rest.endIndex
        return rest[..<end]
            .split(separator: "\n", omittingEmptySubsequences: false)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            .joined(separator: "\n")
    }
}

/// Counts `runtimeExecutionOwnerJournalDidChange` posts for one task. Posts
/// are delivered on the posting thread, so the count is current on return.
private final class JournalChangeRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var observed = 0
    private var token: NSObjectProtocol?

    init(taskID: UUID) {
        token = NotificationCenter.default.addObserver(forName: .runtimeExecutionOwnerJournalDidChange,
                                                       object: nil, queue: nil) { [weak self] notification in
            guard let self, let change = notification.object as? RuntimeExecutionOwnerJournalChange,
                  change.taskID == taskID else { return }
            lock.withLock { self.observed += 1 }
        }
    }

    deinit { token.map(NotificationCenter.default.removeObserver) }

    var count: Int { lock.withLock { observed } }
}
