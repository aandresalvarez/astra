import Darwin
import Foundation
import SwiftData
import Testing
import ASTRACore
import ASTRAModels
@testable import ASTRAPersistence
@testable import ASTRA

/// A person stopped a run and its exit saw a child that was already dying.
/// Nothing asked again, so the task refused every later message.
@Suite("A stopped run whose group emptied late", .serialized)
@MainActor
struct RuntimeCancelledGroupLookTests {
    @Test("The stopped task takes its next message once the group is gone, and only that", arguments:
        ["safe", "safeToolFree", "reusedPID", "liveGroup", "unreaped", "settling", "notCancelled", "otherRequest", "retry", "sshPossible"])
    func nextMessage(shape: String) async throws {
        let h = try HeadlessChatHarness(persistentStore: true); defer { h.cleanup() }
        let task = h.makeTask(runtime: .copilotCLI, goal: "Partial work", model: "test")
        let stopped = try followUp("Original instruction", task, h)
        let run = TaskRun(task: task); h.context.insert(run)
        run.status = .cancelled; run.typedStopReason = .cancelled; run.completedAt = Date()
        run.executionEnvironmentSnapshotJSON = ExecutionEnvironmentStore.encodeSnapshot(.host)
        _ = TaskTurnRequestStateMachine.transition(stopped, to: .admitted)
        _ = TaskTurnRequestStateMachine.transition(stopped, to: .running, runID: run.id)
        _ = TaskTurnRequestStateMachine.transition(stopped, to: .cancelled, terminalReason: "cancelled_by_user")
        task.status = .cancelled
        var receipt = try RuntimeRecoveryTestReceipt.install(task: task, run: run, context: h.context, toolsStopped: false)
        receipt.state = .unverified; receipt.providerLaunchCount = 1
        receipt.cancellationRequested = shape != "notCancelled"
        receipt.continuingUserRequestID = shape == "otherRequest" ? UUID() : stopped.id
        receipt.settlementInProgress = shape == "settling"
        receipt.settlementLocalWorkStopped = true; receipt.settlementToolsStopped = true
        receipt.resourcesReleased = false
        receipt.resourceClaims = TaskExecutionResourceAdmissionPolicy.lockClaims(for: nil, task: task,
            runMode: "previous", sandboxEnforcement: .off)
        // A leader that was reaped while its child keeps the group alive.
        var child: Int32?
        defer { if let child { kill(child, SIGKILL) } }
        if shape == "liveGroup" {
            let result = await ProcessBinaryRunner().run(path: "/bin/sh",
                args: ["-c", "sleep 60 >/dev/null 2>&1 & echo $!"], timeout: 5,
                environment: nil, currentDirectory: nil, terminateProcessGroup: true, verifyProcessGroupStop: true)
            child = try #require(Int32(result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)))
        }
        let identity: RuntimeProcessIdentity = switch shape {
        case "reusedPID": .init(pid: getpid(), startedSeconds: 1, startedMicroseconds: 1)
        case "liveGroup": .init(pid: getpgid(try #require(child)), startedSeconds: 1, startedMicroseconds: 1)
        default: receipt.stopProof!.process
        }
        if shape == "liveGroup" {
            try #require(identity.pid > 1 && identity.pid != getpgrp())
            #expect(identity.presence == .absent && kill(-identity.pid, 0) == 0)
        }
        receipt.providerProcess = identity
        receipt.stopProof = .init(executionID: receipt.executionID, process: identity, reaped: shape != "unreaped",
            processGroupEmpty: false, toolsStopped: shape == "safeToolFree", remoteWorkExcluded: shape != "sshPossible", capturedAt: Date())
        let store = RuntimeExecutionOwner.store(in: h.context)
        try store.acquire(taskID: task.id, taskOwnerID: task.persistentModelID).save(receipt)
        try h.context.save()
        let next = try followUp("Something else instead", task, h)
        if shape == "retry" { next.kind = .retry }

        let permitted = RuntimeCompletedUserTurnContinuation.permits(task: task, request: next, context: h.context)
        let admits = shape.hasPrefix("safe")
        #expect(permitted == admits)
        // Retry and every other task still need the original proof.
        #expect(RuntimeExecutionOwner.retryDecision(task: task, context: h.context) == .blocked)
        let other = h.makeTask(runtime: .claudeCode, goal: "Competing", model: "test")
        #expect(RuntimeExecutionOwner.acquire(task: other, context: h.context, maxRunSeconds: 60) == nil)
        #expect(!RuntimeCompletedUserTurnContinuation.hasEndedTurn(receipt, task: task, context: h.context))
        guard admits else {
            #expect(RuntimeExecutionOwner.acquire(task: task, context: h.context, maxRunSeconds: 60, userRequest: next) == nil)
            #expect(try RuntimeExecutionOwner.existing(task: task, context: h.context) == receipt)
            // What the task shows agrees with what admission answers.
            if ["sshPossible", "liveGroup"].contains(shape) {
                #expect(RuntimeRecoveryPresentation.blockedMessage(task: task, context: h.context) != nil)
            }
            // The banner clears by itself only where the group can still empty.
            #expect(RuntimeExecutionOwnerJournalSnapshot.read(task: task, context: h.context).awaitsForeignProcessExit
                == ["reusedPID", "liveGroup"].contains(shape))
            if shape == "liveGroup" {
                // Without a finished settlement the group's exit would change nothing.
                var unsettled = receipt; unsettled.settlementInProgress = true
                #expect(!RuntimeExecutionOwnerJournalSnapshot.waitsOnStoppedGroup(unsettled))
                var unverified = receipt; unverified.sessionVerificationPending = true
                #expect(!RuntimeExecutionOwnerJournalSnapshot.waitsOnStoppedGroup(unverified))
                // It ends the child itself, so the cleanup must not signal that PID again.
                let leftover = try #require(child); child = nil
                try await parkedMessageStarts(next, task, h, receipt, whenEnded: leftover)
            }
            return
        }
        #expect(!RuntimeExecutionOwnerJournalSnapshot.read(task: task, context: h.context).awaitsForeignProcessExit)
        #expect(RuntimeRecoveryPresentation.blockedMessage(task: task, context: h.context) == nil)
        // A message saved before ASTRA restarted waits on; it is not failed.
        _ = TaskTurnRequestStateMachine.transition(next, to: .waitingForResource)
        try h.context.save()
        _ = TaskTurnRequestRecoveryService.recoverInterruptedRequests(modelContext: h.context, autoExportWorkspaces: false)
        #expect(next.state.isActive && next.runID == nil)
        let queue = TaskQueue(poolSize: 0); queue.refreshResourceOwnership(in: h.context)
        let claims = queue.resourceLockClaims(for: next, task: task, runMode: "continue")
        // The stopped worker's lease was refused while the group was not empty.
        let stale = (receipt.resourceClaims ?? []).map { $0.leased(UUID()) }
        queue.localResourceLocks = stale
        #expect(queue.acquireResourceLocksIfAvailable(claims, task: task, modelContext: h.context) == claims)
        #expect(queue.localResourceLocks == claims)
        // The hand-over is in the history, and says the reservation was kept.
        #expect(task.events.filter { $0.type == TaskResourceLockEventTypes.released
            && $0.payload.contains("settled_turn_durable_owner_retained") }.count == stale.count)
        let owner = try #require(RuntimeExecutionOwner.acquire(task: task, context: h.context,
            maxRunSeconds: 60, userRequest: next, resourceClaims: claims))
        // The earlier receipt keeps the proof its exit recorded.
        #expect(owner.record.ownerID == receipt.ownerID)
        #expect(try store.retainedExecutions(of: owner.record) == [receipt])
        // Had it run and ended cleanly, its own validation could run where the
        // stopped run's tools were proven stopped. The folder stays reserved.
        var ended = owner.record
        ended.state = .finished; ended.providerProcess = receipt.providerProcess
        ended.settlementInProgress = false; ended.settlementLocalWorkStopped = true; ended.settlementToolsStopped = true
        ended.stopProof = .init(executionID: ended.executionID, process: identity, reaped: true,
            processGroupEmpty: true, toolsStopped: true, remoteWorkExcluded: true, capturedAt: Date())
        #expect(!ended.canReplace)
        #expect(RuntimeCompletedUserTurnContinuation.onlyReservesForStoppedGroup(ended, context: h.context)
            == (shape == "safeToolFree"))
        // A later turn reaches the stopped run through the turns between them.
        try store.retain(ended)
        var later = ended
        later.executionID = UUID(); later.retainedExecutionHead = ended.executionID
        later.stopProof = .init(executionID: later.executionID, process: identity, reaped: true,
            processGroupEmpty: true, toolsStopped: true, remoteWorkExcluded: true, capturedAt: Date())
        #expect(RuntimeCompletedUserTurnContinuation.onlyReservesForStoppedGroup(later, context: h.context)
            == (shape == "safeToolFree"))
        // So does one that never launched, and another process that took the
        // stopped provider's number after the message was admitted.
        var reused = receipt
        reused.executionID = UUID()
        reused.providerProcess = .init(pid: getpid(), startedSeconds: 1, startedMicroseconds: 1)
        reused.stopProof = .init(executionID: reused.executionID, process: reused.providerProcess!, reaped: true,
            processGroupEmpty: false, toolsStopped: shape == "safeToolFree", remoteWorkExcluded: true, capturedAt: Date())
        try store.retain(reused)
        var unlaunched = owner.record
        unlaunched.executionID = UUID(); unlaunched.state = .notStarted
        unlaunched.retainedExecutionHead = reused.executionID
        try store.retain(unlaunched)
        later.retainedExecutionHead = unlaunched.executionID
        #expect(RuntimeCompletedUserTurnContinuation.onlyReservesForStoppedGroup(later, context: h.context)
            == (shape == "safeToolFree"))
        // One of them that left tools unproven ends the allowance.
        var unproven = ended
        unproven.executionID = UUID()
        unproven.stopProof = .init(executionID: unproven.executionID, process: identity, reaped: true,
            processGroupEmpty: true, toolsStopped: false, remoteWorkExcluded: true, capturedAt: Date())
        try store.retain(unproven)
        later.retainedExecutionHead = unproven.executionID
        #expect(!RuntimeCompletedUserTurnContinuation.onlyReservesForStoppedGroup(later, context: h.context))
        ended.stopProof = nil
        #expect(!RuntimeCompletedUserTurnContinuation.onlyReservesForStoppedGroup(ended, context: h.context))
        owner.finish()

        // It launched nothing, which must not end what the stopped run still reserves.
        #expect(try RuntimeExecutionOwner.existing(task: task, context: h.context)?.resourcesReleased != true)
        #expect(RuntimeExecutionOwner.retryDecision(task: task, context: h.context) == .blocked)
        #expect(RuntimeExecutionOwner.acquire(task: other, context: h.context, maxRunSeconds: 60) == nil)
        // The attempt never launched, so the stopped run still answers for the same message.
        #expect(RuntimeCompletedUserTurnContinuation.permits(task: task, request: next, context: h.context))
    }

    /// The queue parks the message, the leftover child exits without a signal
    /// or a journal write, and the same message reaches the provider.
    private func parkedMessageStarts(_ request: TaskTurnRequest, _ task: AgentTask, _ h: HeadlessChatHarness,
                                     _ receipt: RuntimeExecutionOwnerRecord, whenEnded child: Int32) async throws {
        let launched = h.rootURL.appendingPathComponent("launched")
        let executable = try h.writeExecutable(named: "copilot", script: HeadlessChatScenarioTests.copilotScript(body: """
            printf '%s\\n' '{"type":"session.mcp_servers_loaded","data":{"servers":[]},"session":{"id":"next","model":"test"}}'
            printf '%s\\n' '{"type":"assistant.message","data":{"content":"Continued"}}'
            printf '%s\\n' '{"type":"result","sessionId":"next","exitCode":0}'
            exit 0
            """, argsFile: launched))
        let worker = h.makeWorker(runtime: .copilotCLI, executablePath: executable)
        let queue = TaskQueue(poolSize: 1, workerFactory: { worker }, sandboxEnforcementProvider: { .off })
        queue.waitingPassFallback = .milliseconds(20)
        #expect(queue.processQueueIfIdle(modelContext: h.context))
        // Counted polls, so a queue that stops looking fails here, not the suite.
        func reaches(_ done: () -> Bool) async -> Bool {
            for _ in 0..<10_000 where !done() { try? await Task.sleep(for: .milliseconds(2)) }
            return done()
        }
        #expect(await reaches { queue.waitingOwnershipPasses >= TaskQueue.waitingOwnershipRefreshInterval + 2 })
        #expect(request.state == .waitingForResource && request.runID == nil)
        #expect(!FileManager.default.fileExists(atPath: launched.path))
        #expect(try RuntimeExecutionOwner.existing(task: task, context: h.context) == receipt)

        kill(child, SIGKILL)
        #expect(await reaches { request.state.isTerminal })
        #expect(request.state == .completed && request.runID != nil)
        #expect(FileManager.default.fileExists(atPath: launched.path))
        let current = try #require(try RuntimeExecutionOwner.existing(task: task, context: h.context))
        #expect(try RuntimeExecutionOwner.store(in: h.context).retainedExecutions(of: current).contains(receipt))
        #expect(await queue.cancelAllAndWait())
    }

    private func followUp(_ text: String, _ task: AgentTask, _ h: HeadlessChatHarness) throws -> TaskTurnRequest {
        let submission = try ExecutionRequestSubmissionService.submitFollowUp(message: text, for: task, into: h.context).get()
        return try #require(try TaskTurnRequestRepository.request(id: submission.requestID, in: h.context))
    }
}
