import Darwin
import Foundation
import SwiftData
import Testing
import ASTRACore
import ASTRAModels
import WorkspaceToolSupport
@testable import ASTRAPersistence
@testable import ASTRA

/// A person stopped a run and its exit saw a child that was already dying.
/// Nothing asked again, so the task refused every later message.
@Suite("A stopped run whose group emptied late", .serialized)
@MainActor
struct RuntimeCancelledGroupLookTests {
    @Test("The stopped task takes its next message once the group is gone, and only that", arguments:
        ["safe", "reusedPID", "liveGroup", "unreaped", "settling", "notCancelled", "otherRequest", "retry",
         "unreadableJobs", "openJob", "missingJob", "endedJob"])
    func nextMessage(shape: String) throws {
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
        // This process's own group stands in for a PID or group that is in use.
        let identity: RuntimeProcessIdentity = switch shape {
        case "reusedPID": .init(pid: getpid(), startedSeconds: 1, startedMicroseconds: 1)
        case "liveGroup": .init(pid: getpgrp(), startedSeconds: 1, startedMicroseconds: 1)
        default: receipt.stopProof!.process
        }
        receipt.providerProcess = identity
        receipt.stopProof = .init(executionID: receipt.executionID, process: identity, reaped: shape != "unreaped",
            processGroupEmpty: false, toolsStopped: false, remoteWorkExcluded: true, capturedAt: Date())
        if shape == "missingJob" { receipt.pendingSSHJobSetDigest = "a set the exit recorded" }
        let store = RuntimeExecutionOwner.store(in: h.context)
        try store.acquire(taskID: task.id, taskOwnerID: task.persistentModelID).save(receipt)
        try h.context.save()
        if shape == "unreadableJobs" {
            let root = RemoteWorkspaceJobRegistration.directory(taskID: task.id, executionID: receipt.executionID, context: h.context)
            try FileManager.default.createDirectory(at: root.appendingPathComponent("jobs"), withIntermediateDirectories: true)
            try Data("{}".utf8).write(to: root.appendingPathComponent("configuration.json"))
        }
        if ["openJob", "missingJob", "endedJob"].contains(shape) {
            let jobs = try sshJobs(h, task: task, owner: receipt)
            if shape != "missingJob" { try jobs.create(sshJob(task, receipt, status: shape == "openJob" ? .running : .succeeded)) }
        }
        let next = try followUp("Something else instead", task, h)
        if shape == "retry" { next.kind = .retry }

        let permitted = RuntimeCompletedUserTurnContinuation.permits(task: task, request: next, context: h.context)
        let admits = ["safe", "endedJob"].contains(shape)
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
            if ["unreadableJobs", "openJob", "missingJob", "liveGroup"].contains(shape) {
                #expect(RuntimeRecoveryPresentation.blockedMessage(task: task, context: h.context) != nil)
            }
            return
        }
        #expect(RuntimeRecoveryPresentation.blockedMessage(task: task, context: h.context) == nil)
        // A message saved before ASTRA restarted waits on; it is not failed.
        _ = TaskTurnRequestStateMachine.transition(next, to: .waitingForResource)
        try h.context.save()
        _ = TaskTurnRequestRecoveryService.recoverInterruptedRequests(modelContext: h.context, autoExportWorkspaces: false)
        #expect(next.state.isActive && next.runID == nil)
        let queue = TaskQueue(poolSize: 0); queue.refreshResourceOwnership(in: h.context)
        let claims = queue.resourceLockClaims(for: next, task: task, runMode: "continue")
        #expect(queue.canAcquireResourceLocks(claims, task: task, context: h.context))
        let owner = try #require(RuntimeExecutionOwner.acquire(task: task, context: h.context,
            maxRunSeconds: 60, userRequest: next, resourceClaims: claims))
        // The earlier receipt keeps the proof its exit recorded.
        #expect(owner.record.ownerID == receipt.ownerID)
        #expect(try store.retainedExecutions(of: owner.record) == [receipt])
        owner.finish()

        // The attempt never launched, so the stopped run still answers for the
        // same message, and an SSH job found open since then refuses it.
        #expect(RuntimeCompletedUserTurnContinuation.permits(task: task, request: next, context: h.context))
        let jobs = try sshJobs(h, task: task, owner: receipt)
        try jobs.create(sshJob(task, receipt, status: .running))
        #expect(!RuntimeCompletedUserTurnContinuation.permits(task: task, request: next, context: h.context))
        #expect(RuntimeExecutionOwner.acquire(task: task, context: h.context, maxRunSeconds: 60, userRequest: next) == nil)
    }

    private func sshJobs(_ h: HeadlessChatHarness, task: AgentTask, owner: RuntimeExecutionOwnerRecord) throws -> RemoteWorkspaceJobStore {
        let root = RemoteWorkspaceJobRegistration.directory(taskID: task.id, executionID: owner.executionID, context: h.context)
        let receipt = try RuntimeExecutionOwner.store(in: h.context).acquire(taskID: task.id, taskOwnerID: owner.taskOwnerID).recordURL
        var config = RemoteWorkspaceJobConfiguration(recordRootPath: root.appendingPathComponent("jobs").path,
            sshExecutable: "/usr/bin/ssh", connections: [], taskID: task.id.uuidString, runID: owner.runID?.uuidString,
            ownerBinding: .init(receiptPath: receipt.path, taskID: task.id.uuidString, runID: try #require(owner.runID).uuidString,
                ownerID: owner.ownerID.uuidString, executionID: owner.executionID.uuidString))
        config.observationSSHOptions = RemoteWorkspaceJobRegistration.observationOptions(task: task)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try RemoteWorkspaceJobProtectedFile.write(JSONEncoder().encode(config), to: root.appendingPathComponent("configuration.json"))
        return RemoteWorkspaceJobStore(rootPath: config.recordRootPath)
    }

    private func sshJob(_ task: AgentTask, _ owner: RuntimeExecutionOwnerRecord, status: RemoteWorkspaceJobStatus) -> RemoteWorkspaceJobRecord {
        var job = RemoteWorkspaceJobRecord(jobID: UUID().uuidString.lowercased(), taskID: task.id.uuidString,
            runID: owner.runID?.uuidString, connection: .init(id: "fixture", name: "Fixture", target: "fixture", arguments: ["fixture"]),
            command: "true", createdAt: Date())
        job.ownerID = owner.ownerID.uuidString; job.executionID = owner.executionID.uuidString; job.status = status
        return job
    }

    private func followUp(_ text: String, _ task: AgentTask, _ h: HeadlessChatHarness) throws -> TaskTurnRequest {
        let submission = try ExecutionRequestSubmissionService.submitFollowUp(message: text, for: task, into: h.context).get()
        return try #require(try TaskTurnRequestRepository.request(id: submission.requestID, in: h.context))
    }
}
