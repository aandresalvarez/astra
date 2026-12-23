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
        let owner = try #require(RuntimeExecutionOwner.acquire(task: task, context: h.context,
            maxRunSeconds: 60, userRequest: next, resourceClaims: claims))
        // The earlier receipt keeps the proof its exit recorded.
        #expect(owner.record.ownerID == receipt.ownerID)
        #expect(try store.retainedExecutions(of: owner.record) == [receipt])
        owner.finish()

        // It launched nothing, which must not end what the stopped run still reserves.
        #expect(try RuntimeExecutionOwner.existing(task: task, context: h.context)?.resourcesReleased != true)
        #expect(RuntimeExecutionOwner.retryDecision(task: task, context: h.context) == .blocked)
        #expect(RuntimeExecutionOwner.acquire(task: other, context: h.context, maxRunSeconds: 60) == nil)
        // The attempt never launched, so the stopped run still answers for the same message.
        #expect(RuntimeCompletedUserTurnContinuation.permits(task: task, request: next, context: h.context))
    }

    private func followUp(_ text: String, _ task: AgentTask, _ h: HeadlessChatHarness) throws -> TaskTurnRequest {
        let submission = try ExecutionRequestSubmissionService.submitFollowUp(message: text, for: task, into: h.context).get()
        return try #require(try TaskTurnRequestRepository.request(id: submission.requestID, in: h.context))
    }
}
