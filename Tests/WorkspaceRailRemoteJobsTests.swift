import Foundation
import Testing
import WorkspaceToolSupport
@testable import ASTRA

/// The remote jobs in the details of a task: one row per SSH job that the task
/// registered, and a status read from the record.
@Suite("Workspace Rail Remote Jobs")
struct WorkspaceRailRemoteJobsTests {
    private typealias Rail = WorkspaceRailSectionPresentation
    private typealias Jobs = WorkspaceRailRemoteJobPresentation

    private static let connection = RemoteWorkspaceJobConnection(
        id: "c1", name: "backup", target: "pcornet-backup", arguments: ["pcornet-backup"]
    )

    private func record(_ id: String, label: String? = "SAS run", status: RemoteWorkspaceJobStatus = .unverified,
                        cancelled: Bool = false, fence: RemoteWorkspaceJobLaunchFence? = nil) -> RemoteWorkspaceJobRecord {
        var job = RemoteWorkspaceJobRecord(jobID: id, connection: Self.connection, command: "bash run.sh",
                                           label: label, createdAt: Date(timeIntervalSince1970: 0))
        job.status = status
        if cancelled { job.cancellationRequestedAt = Date(timeIntervalSince1970: 1) }
        job.launchFence = fence
        return job
    }

    @Test("a task without remote jobs has no row")
    func noJobsNoRow() {
        #expect(Rail.remoteJobRows(Rail.RemoteJobFacts()).isEmpty)
    }

    @Test("jobs get one row each, in the order of the journal")
    func jobsMakeRows() {
        let facts = Jobs.facts(jobs: [
            record("a", label: "q02 SAS run", cancelled: true, fence: .legacySealed),
            record("b", label: "q02 SAS run attempt 2", status: .running)
        ], checkError: nil)
        let rows = Rail.remoteJobRows(facts)
        #expect(rows.map(\.kind) == [.remoteJob(id: "a"), .remoteJob(id: "b")])
        #expect(rows.map(\.title) == ["q02 SAS run", "q02 SAS run attempt 2"])
        #expect(rows.map(\.value) == ["Launch blocked", "Running"])
    }

    @Test("a failed check with no listed job still has a row to live on")
    func checkFailureWithoutJobs() {
        let rows = Rail.remoteJobRows(Jobs.facts(jobs: [], checkError: "Remote job check failed"))
        #expect(rows.map(\.kind) == [.remoteJobsCheckFailed])
        #expect(rows.map(\.title) == ["Last check failed"])
    }

    @Test("status reads the cancellation first: blocked, then pending, then the job's own status")
    func statusText() {
        #expect(Jobs.statusText(record("a", cancelled: true, fence: .legacySealed)) == "Launch blocked")
        #expect(Jobs.statusText(record("a", cancelled: true)) == "Cancellation pending")
        #expect(Jobs.statusText(record("a", status: .cancelled, cancelled: true, fence: .cancelledBeforeStart)) == "Cancelled")
        #expect(Jobs.statusText(record("a", status: .timedOut)) == "Timed out")
        #expect(Jobs.statusText(record("a")) == "Unverified")
    }

    @Test("Cancel job is offered only while a cancellation can still change something")
    func cancelAvailability() {
        #expect(Jobs.canCancel(record("a", status: .running)))
        #expect(!Jobs.canCancel(record("a", status: .running, cancelled: true)))
        #expect(!Jobs.canCancel(record("a", cancelled: true, fence: .legacySealed)))
        #expect(!Jobs.canCancel(record("a", status: .succeeded)))
    }

    @Test("a refresh walking several job folders never empties the list, and keeps its order")
    func refreshKeepsUnreachedJobs() {
        let a = record("a"), b = record("b"), c = record("c")
        var seenB = b
        seenB.lastVerifiedAt = Date(timeIntervalSince1970: 9)
        let ids = { (jobs: [RemoteWorkspaceJobRecord]) in jobs.map(\.jobID) }
        // An empty folder first: publishing [] here would empty the list.
        #expect(ids(RemoteWorkspaceJobMonitor.interimJobs(observed: [], current: [], previous: [a, b, c])) == ["a", "b", "c"])
        let midway = RemoteWorkspaceJobMonitor.interimJobs(observed: [a], current: [seenB], previous: [a, b, c])
        #expect(ids(midway) == ["a", "b", "c"])
        #expect(midway[1].lastVerifiedAt == seenB.lastVerifiedAt)
    }

    @Test("cancelling one job refreshes its folder in place and keeps the others listed")
    func cancellationKeepsOtherJobs() {
        var cancelled = record("b")
        cancelled.cancellationRequestedAt = Date(timeIntervalSince1970: 5)
        let jobs = RemoteWorkspaceJobMonitor.replacingJobs([record("a"), record("b"), record("c")], with: [cancelled, record("d")])
        #expect(jobs.map(\.jobID) == ["a", "b", "c", "d"])
        #expect(jobs[1].cancellationRequestedAt != nil)
    }

    @Test("a job is settled when no automatic check is left for it")
    func settledJobs() {
        func settled(_ jobs: [RemoteWorkspaceJobRecord], awaited: Bool = false) -> [Bool] {
            Jobs.facts(jobs: jobs, checkError: nil, awaited: awaited).jobs.map(\.isSettled)
        }
        let blocked = record("a", cancelled: true, fence: .legacySealed)
        #expect(settled([blocked, record("b", status: .succeeded)]) == [true, true])
        #expect(settled([blocked, record("b", status: .running)]) == [true, false])
        // Another request waits on a fresh check of it: still being checked.
        #expect(settled([blocked], awaited: true) == [false])
    }

    @Test("an unlabeled job is named by its connection")
    func labelFallback() {
        #expect(Jobs.label(record("a", label: "  ")) == "pcornet-backup")
        #expect(Jobs.label(record("a", label: nil)) == "pcornet-backup")
    }
}
