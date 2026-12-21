import Darwin
import Foundation
import SwiftData
import Testing
import ASTRACore
import ASTRAModels
import WorkspaceToolSupport
@testable import ASTRAPersistence
@testable import ASTRA

/// A reservation ends when nothing its owner started can still act. The rule
/// reads present facts and never the outcome of the work.
@Suite("A reservation ends when nothing of its owner can still act", .serialized)
@MainActor
struct RuntimeReservationReleaseTests {
    private static let dead = RuntimeProcessIdentity(pid: Int32.max, startedSeconds: 1, startedMicroseconds: 1)
    private static var alive: RuntimeProcessIdentity {
        get throws { try #require(RuntimeProcessIdentity.read(ProcessInfo.processInfo.processIdentifier)) }
    }

    private func run(_ task: AgentTask, _ h: HeadlessChatHarness, status: RunStatus = .completed,
                     reason: TaskRunStopReason = .completed) -> TaskRun {
        let run = TaskRun(task: task)
        run.startedAt = Date().addingTimeInterval(-25)
        run.status = status; run.typedStopReason = reason; run.completedAt = Date().addingTimeInterval(-20)
        run.executionEnvironmentSnapshotJSON = ExecutionEnvironmentStore.encodeSnapshot(.host)
        h.context.insert(run)
        return run
    }

    /// An execution that used tools: reaped, group empty, no SSH route, and a
    /// transcript that could not show the tools stopped.
    private func record(_ task: AgentTask, run: TaskRun, owner: UUID = UUID(),
                        state: RuntimeExecutionOwnerRecord.State = .finished) -> RuntimeExecutionOwnerRecord {
        let execution = UUID()
        var value = RuntimeExecutionOwnerRecord(taskID: task.id, ownerID: owner, executionID: execution, runID: run.id,
            appProcess: Self.dead, providerProcess: Self.dead, runtime: task.resolvedRuntimeID.rawValue, sessionID: nil,
            state: state, limits: .init(tokenCeiling: 1_000, turnsRemaining: 4, secondsRemaining: 60, tokensSpent: 10, costSpent: 0),
            stopProof: .init(executionID: execution, process: Self.dead, reaped: true, processGroupEmpty: true,
                toolsStopped: false, remoteWorkExcluded: true, capturedAt: Date().addingTimeInterval(-20)),
            updatedAt: Date())
        value.taskOwnerID = task.persistentModelID
        value.providerLaunchCount = 1
        value.settlementInProgress = false; value.settlementLocalWorkStopped = true; value.settlementToolsStopped = true
        value.resourceClaims = TaskExecutionResourceAdmissionPolicy.lockClaims(for: nil, task: task, runMode: "previous", sandboxEnforcement: .off)
        value.resourcesReleased = false
        return value
    }

    private func proof(_ record: inout RuntimeExecutionOwnerRecord, reaped: Bool = true, groupEmpty: Bool = true,
                       toolsStopped: Bool = false, remoteExcluded: Bool = true, managed: Bool? = nil,
                       survivors: RuntimeLocalSurvivorObservation? = nil) {
        let old = record.stopProof!
        var value = RuntimeExecutionStopProof(executionID: old.executionID, process: old.process, reaped: reaped,
            processGroupEmpty: groupEmpty, toolsStopped: toolsStopped, remoteWorkExcluded: remoteExcluded,
            capturedAt: old.capturedAt, managedSSHOnly: managed)
        value.localSurvivors = survivors
        record.stopProof = value
    }

    private func save(_ record: RuntimeExecutionOwnerRecord, _ h: HeadlessChatHarness) throws {
        let lease = try RuntimeExecutionOwner.store(in: h.context).acquire(taskID: record.taskID, taskOwnerID: record.taskOwnerID)
        try lease.save(record)
    }

    private func holder(_ h: HeadlessChatHarness, status: RunStatus = .completed,
                        reason: TaskRunStopReason = .completed) throws -> (AgentTask, TaskRun) {
        let task = h.makeTask(runtime: .claudeCode, goal: "Earlier work", model: "test")
        task.status = status == .completed ? .completed : .failed
        let run = run(task, h, status: status, reason: reason)
        try h.context.save()
        return (task, run)
    }

    private func observation(_ record: RuntimeExecutionOwnerRecord, survivors: [RuntimeLocalSurvivorObservation.Survivor]) -> RuntimeLocalSurvivorObservation {
        .init(launch: .init(scope: UUID().uuidString, root: "/tmp", provider: record.providerProcess!, ended: record.stopProof!.capturedAt),
              observedAt: record.stopProof!.capturedAt, complete: true, survivors: survivors)
    }

    /// The journal's own change time must predate the boot, so the boot used
    /// here is a moment after everything was written.
    private var afterEverything: Date { Date().addingTimeInterval(3) }

    private func verdict(_ record: RuntimeExecutionOwnerRecord, _ task: AgentTask, _ h: HeadlessChatHarness, boot: Date?,
                         now: [RuntimeLocalSurvivorObservation.Survivor]? = []) throws -> RuntimeReservationRelease.Verdict {
        let store = RuntimeExecutionOwner.store(in: h.context)
        let lease = try store.acquire(taskID: record.taskID, taskOwnerID: record.taskOwnerID)
        return RuntimeReservationRelease.verdict(record, task: task, journal: lease.recordURL, store: store,
            context: h.context, bootedAt: boot) { launch in
                .init(launch: launch, observedAt: Date(), complete: now != nil, survivors: now ?? [])
            }
    }

    @Test("The outcome of the work never decides: every ended turn that predates the boot is released",
          arguments: [RunStatus.completed, .failed, .timeout, .budgetExceeded, .cancelled],
                     [RuntimeExecutionOwnerRecord.State.finished, .stopped, .unverified])
    func outcomeAndStateAreNotRead(status: RunStatus, state: RuntimeExecutionOwnerRecord.State) throws {
        let h = try HeadlessChatHarness(persistentStore: true); defer { h.cleanup() }
        let reason: TaskRunStopReason = status == .completed ? .completed : status == .cancelled ? .cancelled : .providerRunWallClockExceeded
        let (task, run) = try holder(h, status: status, reason: reason)
        var saved = record(task, run: run, state: state)
        saved.inheritedToolUncertainty = true
        if status == .cancelled { saved.cancellationRequested = true }
        try save(saved, h)
        #expect(try verdict(saved, task, h, boot: afterEverything) == .release(.hostRestart))
        // In the same boot the transcript could not show the tools stopped and nothing else can answer.
        #expect(try verdict(saved, task, h, boot: Date().addingTimeInterval(-600)) == .held([.lostRun]))
    }

    @Test("Each fact holds the reservation alone and is named", arguments: [
        "running", "sessionPending", "providerAlive", "container", "noPlacement", "otherRuntime",
        "settling", "settlementTools", "unreaped", "groupNotEmpty", "survivorAlive", "newSurvivor",
        "tableUnreadable", "noBootTime", "journalAfterBoot", "supervisorAlive"])
    func eachFactHolds(fault: String) throws {
        let h = try HeadlessChatHarness(persistentStore: true); defer { h.cleanup() }
        let (task, run) = try holder(h)
        var saved = record(task, run: run)
        var boot: Date? = afterEverything
        var now: [RuntimeLocalSurvivorObservation.Survivor]? = []
        let mine = RuntimeLocalSurvivorObservation.Survivor(process: try Self.alive, name: "node")
        let gone = RuntimeLocalSurvivorObservation.Survivor(process: .init(pid: Int32.max - 1, startedSeconds: 1, startedMicroseconds: 1), name: "node")
        let expected: [RuntimeReservationRelease.Blocker]
        switch fault {
        case "running":
            let other = TaskRun(task: task); other.startedAt = Date().addingTimeInterval(-100); other.status = .running; h.context.insert(other)
            expected = [.taskWorking]
        case "sessionPending": saved.sessionVerificationPending = true; expected = [.sessionUnverified]
        case "providerAlive":
            saved.providerProcess = try Self.alive
            saved.stopProof = .init(executionID: saved.executionID, process: try Self.alive, reaped: true, processGroupEmpty: true,
                toolsStopped: false, remoteWorkExcluded: true, capturedAt: Date().addingTimeInterval(-20))
            // Its exit cannot be asked yet, so the rest is not known.
            expected = [.providerAlive(pid: try Self.alive.pid), .unasked]
        case "container":
            var environment = WorkspaceExecutionEnvironment.host; environment.kind = .dockerImage
            run.executionEnvironmentSnapshotJSON = ExecutionEnvironmentStore.encodeSnapshot(environment)
            // A restart ends every container ASTRA starts, so this is asked in the same boot.
            boot = Date().addingTimeInterval(-600); proof(&saved, toolsStopped: true); expected = [.container]
        case "noPlacement": run.executionEnvironmentSnapshotJSON = nil; expected = [.placementUnrecorded]
        case "otherRuntime": saved.runtime = "another_runtime"; expected = [.placementUnrecorded]
        // The three below are answered by a restart, so they are asked in the same boot.
        case "settling": saved.settlementInProgress = true; boot = Date().addingTimeInterval(-600); proof(&saved, toolsStopped: true); expected = [.settlementUnconfirmed]
        case "settlementTools": saved.settlementToolsStopped = false; boot = Date().addingTimeInterval(-600); proof(&saved, toolsStopped: true); expected = [.settlementUnconfirmed]
        case "unreaped": proof(&saved, reaped: false, toolsStopped: true); boot = Date().addingTimeInterval(-600); expected = [.lostRun]
        case "groupNotEmpty": proof(&saved, groupEmpty: false, toolsStopped: true); boot = Date().addingTimeInterval(-600); expected = [.lostRun]
        case "survivorAlive": proof(&saved, survivors: observation(saved, survivors: [mine])); boot = nil; expected = [.survivors([mine])]
        case "newSurvivor": proof(&saved, survivors: observation(saved, survivors: [gone])); boot = nil; now = [mine]; expected = [.survivors([mine])]
        case "tableUnreadable": proof(&saved, survivors: observation(saved, survivors: [gone])); boot = nil; now = nil; expected = [.processTableUnreadable]
        case "noBootTime": boot = nil; expected = [.lostRun]
        case "journalAfterBoot": boot = Date().addingTimeInterval(-10); expected = [.lostRun]
        default:
            saved = RuntimeExecutionOwnerRecord(taskID: saved.taskID, taskOwnerID: saved.taskOwnerID, ownerID: saved.ownerID,
                executionID: saved.executionID, runID: saved.runID, appProcess: try Self.alive, providerProcess: saved.providerProcess,
                runtime: saved.runtime, sessionID: nil, state: .finished, limits: saved.limits, stopProof: saved.stopProof,
                settlementInProgress: false, settlementLocalWorkStopped: true, settlementToolsStopped: true,
                resourceClaims: saved.resourceClaims, providerLaunchCount: 1, resourcesReleased: false, updatedAt: saved.updatedAt)
            expected = [.lostRun]
        }
        try save(saved, h); try h.context.save()
        #expect(try verdict(saved, task, h, boot: boot, now: now) == .held(expected))
        #expect(expected.filter { $0 != .unasked }.allSatisfy { $0.isRunning } == ["running", "providerAlive", "survivorAlive", "newSurvivor"].contains(fault))
        // The driver changes nothing while a fact holds.
        let store = RuntimeExecutionOwner.store(in: h.context)
        try RuntimeReservationRelease.reconcile(in: store, context: h.context, bootedAt: boot) { launch in
            .init(launch: launch, observedAt: Date(), complete: now != nil, survivors: now ?? [])
        }
        #expect(try RuntimeExecutionOwner.existing(task: task, context: h.context) == saved)
        #expect(try !RuntimeResourceOwnership.claims(in: store, context: h.context).isEmpty)
    }

    @Test("A container run is released once Docker said its container is gone and this Mac shows nothing left",
          arguments: ["gone", "survivorExited", "noAnswer", "survivorAlive", "tableUnreadable", "failedTurn", "neverAsked", "restart"])
    func containerRun(shape: String) throws {
        let h = try HeadlessChatHarness(persistentStore: true); defer { h.cleanup() }
        let failed = shape == "failedTurn"
        let (task, run) = try holder(h, status: failed ? .failed : .completed, reason: failed ? .failed : .completed)
        var environment = WorkspaceExecutionEnvironment.host; environment.kind = .dockerImage
        run.executionEnvironmentSnapshotJSON = ExecutionEnvironmentStore.encodeSnapshot(environment)
        var saved = record(task, run: run, state: failed ? .unverified : .finished)
        let mine = RuntimeLocalSurvivorObservation.Survivor(process: try Self.alive, name: "astra-workspace")
        let gone = RuntimeLocalSurvivorObservation.Survivor(process: .init(pid: Int32.max - 1, startedSeconds: 1, startedMicroseconds: 1), name: "astra-workspace")
        var boot = Date().addingTimeInterval(-600)
        var now: [RuntimeLocalSurvivorObservation.Survivor]? = []
        var expected = RuntimeReservationRelease.Verdict.release(.processTable)
        // A receipt from before Docker was asked has neither answer.
        if shape != "neverAsked", shape != "restart" {
            proof(&saved, survivors: observation(saved, survivors: shape == "survivorExited" ? [gone] : shape == "survivorAlive" ? [mine] : []))
            saved.stopProof?.container = .init(name: "astra-x", endedAt: shape == "noAnswer" ? nil : Date())
        }
        switch shape {
        case "noAnswer": expected = .held([.container])
        case "survivorAlive": expected = .held([.survivors([mine])])
        case "tableUnreadable": now = nil; expected = .held([.processTableUnreadable])
        case "neverAsked": expected = .held([.container, .lostRun])
        case "restart": boot = afterEverything; expected = .release(.hostRestart)
        default: break
        }
        try save(saved, h); try h.context.save()
        #expect(try verdict(saved, task, h, boot: boot, now: now) == expected)
        let store = RuntimeExecutionOwner.store(in: h.context)
        try RuntimeReservationRelease.reconcile(in: store, context: h.context, bootedAt: boot) { launch in
            .init(launch: launch, observedAt: Date(), complete: now != nil, survivors: now ?? [])
        }
        let released = if case .release = expected { true } else { false }
        #expect(try RuntimeResourceOwnership.claims(in: store, context: h.context).isEmpty == released)
    }

    /// A registration for the execution, as a launch with an SSH route leaves it.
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

    @Test("A tool run where an SSH route was open is judged by this Mac alone",
          arguments: ["beforeBoot", "cleanTable", "survivor", "helperOnly", "helperOnlySurvivor", "noObservation"])
    func sshRouteAloneDoesNotHold(shape: String) throws {
        let h = try HeadlessChatHarness(persistentStore: true); defer { h.cleanup() }
        let (task, run) = try holder(h)
        var saved = record(task, run: run)
        let mine = RuntimeLocalSurvivorObservation.Survivor(process: try Self.alive, name: "ssh")
        var boot: Date? = Date().addingTimeInterval(-600)
        let expected: RuntimeReservationRelease.Verdict
        switch shape {
        case "beforeBoot": proof(&saved, remoteExcluded: false); boot = afterEverything; expected = .release(.hostRestart)
        // The exit recorded what the process table showed, and it is asked again now.
        case "cleanTable": proof(&saved, remoteExcluded: false, survivors: observation(saved, survivors: [])); expected = .release(.processTable)
        // A local `ssh` that is still running is a survivor like any other.
        case "survivor": proof(&saved, remoteExcluded: false, survivors: observation(saved, survivors: [mine])); expected = .held([.survivors([mine])])
        // The only tool was ASTRA's SSH helper, which starts nothing here that outlives the launch.
        case "helperOnly": proof(&saved, remoteExcluded: false, managed: true); expected = .release(.exitProof)
        // Where the exit also asked the process table, a recorded survivor still holds.
        case "helperOnlySurvivor":
            proof(&saved, remoteExcluded: false, managed: true, survivors: observation(saved, survivors: [mine]))
            expected = .held([.survivors([mine])])
        // A receipt from before the exit recorded this has nothing to ask the table about.
        default: proof(&saved, remoteExcluded: false); expected = .held([.lostRun])
        }
        try save(saved, h); try h.context.save()
        #expect(try verdict(saved, task, h, boot: boot) == expected)
        let store = RuntimeExecutionOwner.store(in: h.context)
        try RuntimeReservationRelease.reconcile(in: store, context: h.context, bootedAt: boot) { launch in
            .init(launch: launch, observedAt: Date(), complete: true, survivors: [])
        }
        let after = try #require(try RuntimeExecutionOwner.existing(task: task, context: h.context))
        guard case .release = expected else { #expect(after == saved); return }
        // The folder is free. Retry is not: the stop proof still says a tool
        // ran where another machine was reachable, and nothing upgraded it.
        #expect(after.resourcesReleased == true && after.stopProof == saved.stopProof && !after.canReplace)
        #expect(try RuntimeResourceOwnership.claims(in: store, context: h.context).isEmpty)
    }

    @Test("An SSH job ASTRA tracks holds the reservation until it ends, and is named",
          arguments: [RemoteWorkspaceJobStatus.starting, .running, .lost, .unverified, .succeeded, .failed, .timedOut, .cancelled])
    func trackedSSHJob(status: RemoteWorkspaceJobStatus) throws {
        let h = try HeadlessChatHarness(persistentStore: true); defer { h.cleanup() }
        let (task, run) = try holder(h)
        var saved = record(task, run: run)
        proof(&saved, remoteExcluded: false)
        try save(saved, h); try h.context.save()
        let jobs = try sshJobs(h, task: task, owner: saved)
        // The registration alone, with no job in it, holds nothing.
        #expect(try verdict(saved, task, h, boot: afterEverything) == .release(.hostRestart))
        let job = sshJob(task, saved, status: status)
        try jobs.create(job)
        #expect(try verdict(saved, task, h, boot: afterEverything)
            == (status.isTerminal ? .release(.hostRestart) : .held([.sshJobs([job.jobID])])))
        #expect(!RuntimeReservationRelease.Blocker.sshJobs([job.jobID]).isRunning)
    }

    @Test("A receipt that recorded SSH jobs holds until they can be found and have ended; the saved set stays unsettled for Retry")
    func recordedSSHJobs() throws {
        let h = try HeadlessChatHarness(persistentStore: true); defer { h.cleanup() }
        let (task, run) = try holder(h)
        var saved = record(task, run: run)
        proof(&saved, remoteExcluded: false, managed: true)
        try save(saved, h); try h.context.save()
        let jobs = try sshJobs(h, task: task, owner: saved)
        let job = sshJob(task, saved, status: .running)
        try jobs.create(job)
        saved.pendingSSHJobSetDigest = try RuntimeWorkspaceRemoteJobs.releaseEvidence(task: task, owner: saved, context: h.context).identity
        try save(saved, h)
        let recorded = try #require(saved.pendingSSHJobSetDigest)
        #expect(try verdict(saved, task, h, boot: afterEverything) == .held([.sshJobs([job.jobID])]))
        // A record that is missing is not an ended job, and neither is a set
        // that is not the one recorded.
        let file = try jobs.recordURL(jobID: job.jobID), kept = try Data(contentsOf: file)
        try FileManager.default.removeItem(at: file)
        #expect(try verdict(saved, task, h, boot: afterEverything) == .held([.sshJobsUnreadable]))
        try kept.write(to: file)
        let extra = sshJob(task, saved, status: .succeeded)
        try jobs.create(extra)
        #expect(try verdict(saved, task, h, boot: afterEverything) == .held([.sshJobsUnreadable]))
        try FileManager.default.removeItem(at: try jobs.recordURL(jobID: extra.jobID))
        #expect(try verdict(saved, task, h, boot: afterEverything) == .held([.sshJobs([job.jobID])]))
        try jobs.update(jobID: job.jobID) { $0.status = .succeeded }
        #expect(try verdict(saved, task, h, boot: afterEverything) == .release(.hostRestart))

        let store = RuntimeExecutionOwner.store(in: h.context)
        try RuntimeReservationRelease.reconcile(in: store, context: h.context, bootedAt: afterEverything)
        let after = try #require(try RuntimeExecutionOwner.existing(task: task, context: h.context))
        // The jobs ended, which ends the reservation. They were not withdrawn
        // before they started, so the saved set is not settled and Retry stays refused.
        #expect(after.resourcesReleased == true && after.pendingSSHJobSetDigest == recorded)
        #expect(after.stopProof == saved.stopProof && !after.canReplace)
    }

    @Test("An earlier execution's recorded job set is checked as it saw it, not only the current receipt's")
    func retainedRecordedSSHJobs() throws {
        let h = try HeadlessChatHarness(persistentStore: true); defer { h.cleanup() }
        let (task, lastRun) = try holder(h)
        let firstRun = run(task, h); firstRun.startedAt = Date().addingTimeInterval(-60); firstRun.completedAt = Date().addingTimeInterval(-50)
        try h.context.save()
        // The earlier turn used SSH jobs, and its exit asked the process table and pinned its jobs.
        var first = record(task, run: firstRun)
        proof(&first, remoteExcluded: false)
        let clean = observation(first, survivors: [])
        first.stopProof?.localSurvivors = clean
        try save(first, h); try h.context.save()
        let jobs = try sshJobs(h, task: task, owner: first)
        let open = sshJob(task, first, status: .running), ended = sshJob(task, first, status: .succeeded)
        try jobs.create(open); try jobs.create(ended)
        first.pendingSSHJobSetDigest = try RuntimeWorkspaceRemoteJobs.releaseEvidence(task: task, owner: first, context: h.context).identity
        // A tool-free follow-up retains it.
        var last = record(task, run: lastRun, owner: first.ownerID)
        proof(&last, toolsStopped: true)
        last.retainedExecutionHead = first.executionID
        let store = RuntimeExecutionOwner.store(in: h.context)
        try save(first, h); try store.retain(first); try save(last, h)
        // One read of the lineage gives each execution the set it saved.
        #expect(try RuntimeWorkspaceRemoteJobs.lineageIdentities(task: task, owner: last, context: h.context)
            == [first.executionID: try #require(first.pendingSSHJobSetDigest), last.executionID: try #require(first.pendingSSHJobSetDigest)])
        let boot = Date().addingTimeInterval(-600)
        #expect(try verdict(last, task, h, boot: boot) == .held([.sshJobs([open.jobID])]))
        // The open job's record goes missing; the ended one is still found.
        try FileManager.default.removeItem(at: try jobs.recordURL(jobID: open.jobID))
        #expect(try verdict(last, task, h, boot: boot) == .held([.sshJobsUnreadable]))
    }

    @Test("What a restart answers: a stale settlement barrier, an unrecorded exit, a registration with no job",
          arguments: ["settling", "settlementTools", "unreaped", "groupNotEmpty", "registrationOnly", "runEndedLater",
                      "noExitRecord", "noExitRecordWithRegistration"])
    func restartAnswers(shape: String) throws {
        let h = try HeadlessChatHarness(persistentStore: true); defer { h.cleanup() }
        let (task, run) = try holder(h, status: .failed, reason: .providerRunWallClockExceeded)
        var saved = record(task, run: run, state: .unverified)
        let store = RuntimeExecutionOwner.store(in: h.context)
        switch shape {
        case "settling": saved.settlementInProgress = true; saved.settlementLocalWorkStopped = false
        case "settlementTools": saved.settlementToolsStopped = false
        case "unreaped": proof(&saved, reaped: false)
        case "groupNotEmpty": proof(&saved, groupEmpty: false)
        case "registrationOnly":
            try FileManager.default.createDirectory(at: store.root.deletingLastPathComponent()
                .appendingPathComponent("remote-jobs/\(task.id.uuidString)"), withIntermediateDirectories: true)
        case "runEndedLater": run.completedAt = Date().addingTimeInterval(60)
        // ASTRA lost the run. A launch with an SSH route leaves a registration
        // folder behind, and that is not remote work either.
        case "noExitRecord": saved.stopProof = nil
        default:
            saved.stopProof = nil
            try FileManager.default.createDirectory(at: store.root.deletingLastPathComponent()
                .appendingPathComponent("remote-jobs/\(task.id.uuidString)"), withIntermediateDirectories: true)
        }
        try save(saved, h); try h.context.save()
        try RuntimeReservationRelease.reconcile(in: store, context: h.context, bootedAt: afterEverything)
        let released = try #require(try RuntimeExecutionOwner.existing(task: task, context: h.context))
        #expect(released.resourcesReleased == true && released.providerSharedStateReleased == true)
        #expect(released.reservationRelease?.basis == .hostRestart && released.reservationRelease?.bootedAt != nil)
        // The folder is free; the execution is not thereby replayable.
        #expect(!released.canReplace && released.stopProof == saved.stopProof && released.state == .unverified)
        // Saved under its own entry name, which a build from before this rule never looks up.
        let entries = try FileManager.default.contentsOfDirectory(atPath: store.root.appendingPathComponent("reconciliations").path)
        #expect(entries == [saved.executionID.uuidString + ".reservation"])
        #expect(try RuntimeResourceOwnership.claims(in: store, context: h.context).isEmpty)
        #expect(RuntimeExecutionOwner.retryDecision(task: task, context: h.context) == .blocked)
    }

    @Test("The process table answers in the same boot once the recorded survivors are gone")
    func processTableAnswers() throws {
        let h = try HeadlessChatHarness(persistentStore: true); defer { h.cleanup() }
        let (task, run) = try holder(h, status: .failed, reason: .providerRunWallClockExceeded)
        var saved = record(task, run: run, state: .unverified)
        let gone = RuntimeLocalSurvivorObservation.Survivor(process: .init(pid: Int32.max - 1, startedSeconds: 1, startedMicroseconds: 1), name: "node")
        proof(&saved, survivors: observation(saved, survivors: [gone]))
        try save(saved, h)
        let store = RuntimeExecutionOwner.store(in: h.context)
        try RuntimeReservationRelease.reconcile(in: store, context: h.context, bootedAt: nil) { launch in
            .init(launch: launch, observedAt: Date(), complete: true, survivors: [])
        }
        let released = try #require(try RuntimeExecutionOwner.existing(task: task, context: h.context))
        #expect(released.resourcesReleased == true && released.reservationRelease?.basis == .processTable)
        #expect(!released.canReplace && released.stopProof == saved.stopProof)
    }

    @Test("Where the stop proof is upgraded today it still is, and the release is saved once")
    func completedOwnerKeepsItsProofUpgrade() throws {
        let h = try HeadlessChatHarness(persistentStore: true); defer { h.cleanup() }
        let (task, run) = try holder(h)
        var original = record(task, run: run)
        original.inheritedToolUncertainty = true
        try save(original, h)
        let store = RuntimeExecutionOwner.store(in: h.context)
        let boot = afterEverything
        try RuntimeReservationRelease.reconcile(in: store, context: h.context, bootedAt: boot)
        let released = try #require(try RuntimeExecutionOwner.existing(task: task, context: h.context))
        #expect(released.resourcesReleased == true && released.canReplace && released.inheritedToolUncertainty == false)
        #expect(released.stopProof?.hostRestart?.bootedAt == boot && released.reservationRelease?.basis == .hostRestart)
        #expect(released.hostNoToolReconciliationOriginalProof == original.stopProof)
        #expect(TaskHistoryRead.events(for: task, ofTypes: [TaskEventTypes.System.runtimeExecutionOwnership.rawValue]).count == 1)
        try RuntimeReservationRelease.reconcile(in: store, context: h.context, bootedAt: boot)
        #expect(try RuntimeExecutionOwner.existing(task: task, context: h.context) == released)
        #expect(TaskHistoryRead.events(for: task, ofTypes: [TaskEventTypes.System.runtimeExecutionOwnership.rawValue]).count == 1)
    }

    @Test("Every earlier execution of the owner is asked the same question", arguments: ["clean", "sshRoute", "settlementOpen", "container"])
    func lineage(fault: String) throws {
        let h = try HeadlessChatHarness(persistentStore: true); defer { h.cleanup() }
        let (task, lastRun) = try holder(h, status: .failed, reason: .providerRunWallClockExceeded)
        let firstRun = run(task, h); firstRun.startedAt = Date().addingTimeInterval(-60); firstRun.completedAt = Date().addingTimeInterval(-50)
        try h.context.save()
        var first = record(task, run: firstRun)
        // A barrier an earlier execution left open, a tool it ran with an SSH
        // route open, and its container are all answered by the restart.
        if fault == "sshRoute" { proof(&first, remoteExcluded: false) }
        if fault == "settlementOpen" { first.settlementToolsStopped = false }
        if fault == "container" {
            var environment = WorkspaceExecutionEnvironment.host; environment.kind = .dockerImage
            firstRun.executionEnvironmentSnapshotJSON = ExecutionEnvironmentStore.encodeSnapshot(environment)
            try h.context.save()
        }
        var last = record(task, run: lastRun, owner: first.ownerID, state: .unverified)
        last.retainedExecutionHead = first.executionID
        let store = RuntimeExecutionOwner.store(in: h.context)
        try save(first, h); try store.retain(first); try save(last, h)
        try RuntimeReservationRelease.reconcile(in: store, context: h.context, bootedAt: afterEverything)
        let current = try #require(try RuntimeExecutionOwner.existing(task: task, context: h.context))
        #expect(current.resourcesReleased == true)
    }

    @Test("A released execution ends the walk: what it retained was answered when it was released",
          arguments: [true, false])
    func releasedExecutionEndsTheLineage(middleReleased: Bool) throws {
        let h = try HeadlessChatHarness(persistentStore: true); defer { h.cleanup() }
        let (task, newRun) = try holder(h, status: .failed, reason: .providerRunWallClockExceeded)
        let oldRun = run(task, h); oldRun.startedAt = Date().addingTimeInterval(-90); oldRun.completedAt = Date().addingTimeInterval(-80)
        let middleRun = run(task, h); middleRun.startedAt = Date().addingTimeInterval(-60); middleRun.completedAt = Date().addingTimeInterval(-50)
        try h.context.save()
        // Read alone, it is a lost run: tools ran, and nothing shows they stopped.
        let oldest = record(task, run: oldRun)
        var middle = record(task, run: middleRun, owner: oldest.ownerID)
        middle.retainedExecutionHead = oldest.executionID
        middle.resourcesReleased = middleReleased
        // The turn after it never launched, and inherited the lineage's uncertainty.
        var newest = record(task, run: newRun, owner: oldest.ownerID, state: .notStarted)
        newest.providerProcess = nil; newest.stopProof = nil; newest.providerLaunchCount = 0
        newest.inheritedToolUncertainty = true
        newest.retainedExecutionHead = middle.executionID
        let store = RuntimeExecutionOwner.store(in: h.context)
        try save(oldest, h); try store.retain(oldest)
        try save(middle, h); try store.retain(middle)
        try save(newest, h)

        // No boot answers here: only the lineage walk decides.
        let answer = try verdict(newest, task, h, boot: nil)
        #expect(answer == (middleReleased ? .release(.exitProof) : .held([.lostRun])))
        try RuntimeReservationRelease.reconcile(in: store, context: h.context, bootedAt: nil)
        let current = try #require(try RuntimeExecutionOwner.existing(task: task, context: h.context))
        #expect(current.resourcesReleased == middleReleased)
    }

    @Test("A live worker's lease is never taken, and a holder that changed is asked again later")
    func liveLease() throws {
        let h = try HeadlessChatHarness(persistentStore: true); defer { h.cleanup() }
        let (task, run) = try holder(h, status: .failed, reason: .providerRunWallClockExceeded)
        let saved = record(task, run: run, state: .unverified)
        try save(saved, h)
        let store = RuntimeExecutionOwner.store(in: h.context)
        do {
            let held = try store.acquire(taskID: task.id, taskOwnerID: task.persistentModelID)
            try RuntimeReservationRelease.reconcile(in: store, context: h.context, bootedAt: afterEverything)
            #expect(try held.read() == saved)
        }
        try RuntimeReservationRelease.reconcile(in: store, context: h.context, bootedAt: afterEverything)
        #expect(try RuntimeExecutionOwner.existing(task: task, context: h.context)?.resourcesReleased == true)
    }

    @Test("After a failed holder is released the next task starts with no decision and inherits nothing")
    func nextTaskStarts() throws {
        let h = try HeadlessChatHarness(persistentStore: true); defer { h.cleanup() }
        let (task, run) = try holder(h, status: .failed, reason: .providerRunWallClockExceeded)
        try save(record(task, run: run, state: .unverified), h)
        let queue = TaskQueue(poolSize: 0)
        let next = h.makeTask(runtime: .codexCLI, goal: "A new instruction", model: "test")
        next.workspace = task.workspace
        let submission = try ExecutionRequestSubmissionService.submitInitial(for: next, into: h.context).get()
        let request = try #require(try TaskTurnRequestRepository.request(id: submission.requestID, in: h.context))
        let claims = queue.resourceLockClaims(for: request, task: next, runMode: "request")
        let store = RuntimeExecutionOwner.store(in: h.context)
        try RuntimeReservationRelease.reconcile(in: store, context: h.context, bootedAt: Date().addingTimeInterval(-600))
        queue.refreshResourceOwnership(in: h.context)
        #expect(!queue.canAcquireResourceLocks(claims))
        try RuntimeReservationRelease.reconcile(in: store, context: h.context, bootedAt: afterEverything)
        queue.refreshResourceOwnership(in: h.context)
        #expect(queue.canAcquireResourceLocks(claims))
        let owner = try #require(RuntimeExecutionOwner.acquire(task: next, context: h.context, maxRunSeconds: 60, userRequest: request))
        defer { owner.finish() }
        #expect(owner.record.workspaceContinuationRequestID == nil && owner.record.inheritedToolUncertainty == false)
    }

    @Test("While a request waits the rule is asked on every tenth pass, and ownership is re-read only after a release")
    func waitingLoopAsksTheRule() throws {
        let h = try HeadlessChatHarness(persistentStore: true); defer { h.cleanup() }
        let (task, run) = try holder(h, status: .failed, reason: .providerRunWallClockExceeded)
        var saved = record(task, run: run, state: .unverified)
        try save(saved, h)
        let queue = TaskQueue(poolSize: 0)
        queue.refreshResourceOwnership(in: h.context)
        let next = h.makeTask(runtime: .codexCLI, goal: "A new instruction", model: "test")
        next.workspace = task.workspace
        let claims = queue.resourceLockClaims(for: nil, task: next, runMode: "task")
        #expect(!queue.canAcquireResourceLocks(claims))
        // Stands in for the fact changing: the exit record now shows nothing was left.
        proof(&saved, toolsStopped: true)
        try save(saved, h)
        for _ in 1..<TaskQueue.waitingOwnershipRefreshInterval { queue.refreshOwnershipWhileWaiting(blocked: true, in: h.context) }
        #expect(!queue.canAcquireResourceLocks(claims))
        // Nothing waiting starts the count again.
        queue.refreshOwnershipWhileWaiting(blocked: false, in: h.context)
        queue.refreshOwnershipWhileWaiting(blocked: true, in: h.context)
        #expect(!queue.canAcquireResourceLocks(claims))
        for _ in 1..<TaskQueue.waitingOwnershipRefreshInterval { queue.refreshOwnershipWhileWaiting(blocked: true, in: h.context) }
        #expect(queue.canAcquireResourceLocks(claims))
        let released = try #require(try RuntimeExecutionOwner.existing(task: task, context: h.context))
        #expect(released.resourcesReleased == true && released.reservationRelease?.basis == .exitProof && !released.canReplace)
    }

    @Test("A waiting pass reads the process table once for a holder's whole lineage, banner and follow-up read included")
    func waitingPassReadsTheProcessTableOnce() throws {
        let h = try HeadlessChatHarness(persistentStore: true); defer { h.cleanup() }
        let (task, _) = try holder(h, status: .failed, reason: .providerRunWallClockExceeded)
        let store = RuntimeExecutionOwner.store(in: h.context)
        // Fourteen executions, as in the holder that stalled, each answered only by the process table.
        var scopes: [String] = []
        var previous: RuntimeExecutionOwnerRecord?
        for index in 0..<14 {
            let turn = run(task, h)
            turn.startedAt = Date().addingTimeInterval(-Double(400 - index * 20))
            turn.completedAt = Date().addingTimeInterval(-Double(390 - index * 20))
            try h.context.save()
            var execution = record(task, run: turn, owner: previous?.ownerID ?? UUID())
            let scope = UUID().uuidString
            scopes.append(scope)
            proof(&execution, survivors: .init(launch: .init(scope: scope, root: "/tmp", provider: Self.dead,
                ended: execution.stopProof!.capturedAt), observedAt: execution.stopProof!.capturedAt, complete: true, survivors: []))
            execution.retainedExecutionHead = previous?.executionID
            try save(execution, h)
            if index < 13 { try store.retain(execution) }
            previous = execution
        }
        // A second holder whose process exits before the first asking pass, so
        // that pass ends a reservation and follows with the full ownership read.
        let (other, otherTurn) = try holder(h, status: .failed, reason: .providerRunWallClockExceeded)
        var otherExecution = record(other, run: otherTurn)
        let otherScope = UUID().uuidString
        proof(&otherExecution, survivors: .init(launch: .init(scope: otherScope, root: "/tmp", provider: Self.dead,
            ended: otherExecution.stopProof!.capturedAt), observedAt: otherExecution.stopProof!.capturedAt, complete: true, survivors: []))
        try save(otherExecution, h)
        // A process the oldest launch left keeps the reservation, so every pass asks the whole lineage.
        let lingering = RuntimeProcessIdentity(pid: 4_242, startedSeconds: 7, startedMicroseconds: 7)
        let stays = RuntimeProcessTable.Entry(identity: lingering, parent: 1, name: "node", scopes: [scopes[0]])
        let exits = RuntimeProcessTable.Entry(identity: .init(pid: 4_343, startedSeconds: 8, startedMicroseconds: 8),
            parent: 1, name: "python", scopes: [otherScope])
        var table = RuntimeProcessTable(observedAt: Date(), entries: [stays, exits], directory: { _ in nil })
        var reads = 0
        let queue = TaskQueue(poolSize: 0)
        queue.readProcessTable = { reads += 1; return table }
        queue.refreshResourceOwnership(in: h.context)
        #expect(reads == 1)
        let next = h.makeTask(runtime: .codexCLI, goal: "A new instruction", model: "test")
        next.workspace = task.workspace
        let claims = queue.resourceLockClaims(for: nil, task: next, runMode: "task")
        #expect(!queue.canAcquireResourceLocks(claims))
        func banner() -> String { queue.resourceBlockerSummary(claims, modelContext: h.context, task: next) }
        // The banner asks every retained execution again, from the read the release rule made.
        // Two holders share the folder, so it counts them rather than naming a process.
        #expect(!banner().isEmpty)
        #expect(reads == 1)
        table = RuntimeProcessTable(observedAt: Date(), entries: [stays], directory: { _ in nil })
        for pass in 1...(TaskQueue.waitingOwnershipRefreshInterval * 3) {
            queue.refreshOwnershipWhileWaiting(blocked: true, in: h.context)
            _ = banner()
            #expect(reads == 1 + pass / TaskQueue.waitingOwnershipRefreshInterval, "pass \(pass)")
        }
        #expect(!queue.canAcquireResourceLocks(claims))
        #expect(banner().contains("node"))
        let current = try #require(try RuntimeExecutionOwner.existing(task: task, context: h.context))
        #expect(current.resourcesReleased == false)
        // The pass that ended it read the table once, its full read included.
        let ended = try #require(try RuntimeExecutionOwner.existing(task: other, context: h.context))
        #expect(ended.resourcesReleased == true)
    }

    @Test("A clean stop whose release a crash never saved is ended on its own exit record and stays replaceable")
    func cleanStopNeverSaved() throws {
        let h = try HeadlessChatHarness(persistentStore: true); defer { h.cleanup() }
        let (task, run) = try holder(h)
        var saved = record(task, run: run, state: .stopped)
        proof(&saved, toolsStopped: true)
        try save(saved, h)
        try RuntimeReservationRelease.reconcile(in: RuntimeExecutionOwner.store(in: h.context), context: h.context,
            bootedAt: Date().addingTimeInterval(-600))
        let ended = try #require(try RuntimeExecutionOwner.existing(task: task, context: h.context))
        #expect(ended.resourcesReleased == true && ended.canReplace && ended.reservationRelease?.basis == .exitProof)
        #expect(ended.stopProof == saved.stopProof)
    }

    @Test("Receipts written before the release record existed decode and encode unchanged")
    func olderReceipts() throws {
        let h = try HeadlessChatHarness(); defer { h.cleanup() }
        let (task, run) = try holder(h)
        let saved = record(task, run: run)
        let data = try JSONEncoder().encode(saved)
        #expect(!String(decoding: data, as: UTF8.self).contains("reservationRelease"))
        #expect(try JSONDecoder().decode(RuntimeExecutionOwnerRecord.self, from: data) == saved)
    }

    @Test("A release that a person decided, as a later build writes it, is read and kept whole")
    func decidedRelease() throws {
        let h = try HeadlessChatHarness(persistentStore: true); defer { h.cleanup() }
        let (task, run) = try holder(h)
        var saved = record(task, run: run)
        saved.resourcesReleased = true
        try save(saved, h)
        // The bytes the later build leaves in the journal.
        let store = RuntimeExecutionOwner.store(in: h.context)
        let url = try store.acquire(taskID: task.id, taskOwnerID: task.persistentModelID).recordURL
        var json = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let request = UUID()
        json["reservationRelease"] = ["basis": "decision", "requestID": request.uuidString, "named": ["process:keyboxd:4821", "ssh_job:abc"]]
        try JSONSerialization.data(withJSONObject: json).write(to: url)
        // Every admission lists every receipt, so one that cannot be read stops them all.
        let read = try #require(try store.records().first { $0.taskID == task.id })
        #expect(read.reservationRelease == .init(basis: .decision, requestID: request, named: ["process:keyboxd:4821", "ssh_job:abc"]))
        #expect(try JSONDecoder().decode(RuntimeExecutionOwnerRecord.self, from: JSONEncoder().encode(read)) == read)
        #expect(RuntimeCompletedUserTurnContinuation.hasEndedReservation(read, task: task, context: h.context))
        // The rule leaves it alone: it holds nothing to release.
        #expect(try RuntimeReservationRelease.reconcile(in: store, context: h.context) == 0)
        #expect(try store.records().first { $0.taskID == task.id } == read)
        // A basis this build does not know cannot be read at all, which is
        // why that one is declared here ahead of the build that writes it.
        // A launch in any test checks every registered journal folder, so
        // this one leaves the registry before it holds an unreadable receipt.
        RuntimeProviderResourceRegistry.unregister(store.root)
        json["reservationRelease"] = ["basis": "not_known_here"]
        try JSONSerialization.data(withJSONObject: json).write(to: url)
        #expect(throws: (any Error).self) { try store.records() }
    }
}
