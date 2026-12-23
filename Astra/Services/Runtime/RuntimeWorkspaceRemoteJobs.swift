import Foundation
import CryptoKit
import SwiftData
import ASTRAModels
import WorkspaceToolSupport

/// Stored only on a request-scoped, protected workspace handoff. It is a
/// user's decision about this job, not a release of the predecessor's owner.
struct ReviewedWorkspaceSSHJob: Codable, Equatable {
    let jobID: String
    let executionID: String
    let nonce: String
    let legacy: Bool
    let status: RemoteWorkspaceJobStatus
    let sealed: Bool
    let reachable: Bool

    func identifies(_ other: Self) -> Bool {
        jobID == other.jobID && executionID == other.executionID && nonce == other.nonce && legacy == other.legacy
    }
}

enum WorkspaceSSHWait: LocalizedError {
    case pending([String])

    var errorDescription: String? {
        switch self {
        case .pending(let ids): Self.summary(ids)
        }
    }

    static func summary(_ ids: [String]) -> String {
        let list = ids.sorted().prefix(4).map { String($0.prefix(8)) }.joined(separator: ", ")
        let noun = ids.count == 1 ? "job" : "jobs"
        return "Waiting for confirmation of \(ids.count) SSH \(noun) (\(list)\(ids.count > 4 ? ", …" : ""))."
    }
}

@MainActor
enum RuntimeWorkspaceRemoteJobs {
    /// The status continuation reviews a job by. A cancellation projected by
    /// an older app from host-only metadata must not silently become a
    /// terminal reviewed job: only a protected withdrawn permit proves it.
    nonisolated static func reviewedStatus(_ job: RemoteWorkspaceJobRecord) -> RemoteWorkspaceJobStatus {
        let protectedWithdrawal = job.schemaVersion == RemoteWorkspaceJobRecord.currentSchemaVersion && job.launchPermit == .withdrawn
        return job.launchFence == .cancelledBeforeStart && !protectedWithdrawal ? .unverified : job.status
    }

    private static func records(_ configurations: [RemoteWorkspaceJobConfiguration]) throws -> [(ReviewedWorkspaceSSHJob, RemoteWorkspaceJobRecord)] {
        var jobs: [(ReviewedWorkspaceSSHJob, RemoteWorkspaceJobRecord)] = []
        for config in configurations {
            for job in try RemoteWorkspaceJobStore(rootPath: config.recordRootPath).records() {
                guard let binding = config.ownerBinding, job.executionID == binding.executionID,
                      job.ownerID == binding.ownerID, job.taskID == config.taskID, job.runID == config.runID,
                      let nonce = job.launchNonce, UUID(uuidString: nonce) != nil else {
                    throw WorkspaceSSHWait.pending([job.jobID])
                }
                let reachable = job.lastObservation?.outcome == .reachable
                // A previous session's process scan cannot approve a legacy
                // handoff after restart. Allow a probe timeout plus two polls.
                let age = job.lastObservation.map { -$0.at.timeIntervalSinceNow } ?? .infinity
                let status = reviewedStatus(job)
                let reviewed = ReviewedWorkspaceSSHJob(jobID: job.jobID, executionID: binding.executionID, nonce: nonce,
                    legacy: job.schemaVersion == 2, status: status,
                    sealed: status == .unverified && job.launch == nil && job.cancellationRequestedAt != nil
                        && ((job.schemaVersion == 2 && job.launchFence == .legacySealed)
                            || ([3, RemoteWorkspaceJobRecord.currentSchemaVersion].contains(job.schemaVersion) && job.launchFence == .cancelledBeforeStart))
                        && reachable && (0...90).contains(age),
                    reachable: reachable)
                jobs.append((reviewed, job))
            }
        }
        return jobs
    }

    static func inventory(task: AgentTask, owner: RuntimeExecutionOwnerRecord, context: ModelContext) throws -> [ReviewedWorkspaceSSHJob] {
        try inventory(RemoteWorkspaceJobRegistration.loadAll(task: task, owner: owner, context: context))
    }

    /// Timeout rechecks must enumerate every current and retained registration
    /// exactly as task-wide recovery does, with the same normalized job policy.
    static func inventory(task: AgentTask, context: ModelContext) throws -> [ReviewedWorkspaceSSHJob] {
        try inventory(RemoteWorkspaceJobRegistration.loadAll(task: task, context: context))
    }

    private static func inventory(_ configurations: [RemoteWorkspaceJobConfiguration]) throws -> [ReviewedWorkspaceSSHJob] {
        try records(configurations).map(\.0).sorted { ($0.executionID, $0.jobID) < ($1.executionID, $1.jobID) }
    }

    /// Keep the exact identities in the owner's decision even if a registration
    /// later disappears. Only a protected permit proving dispatch was never authorized
    /// can supplement independently clean provider and settlement evidence.
    static func releaseEvidence(task: AgentTask, owner: RuntimeExecutionOwnerRecord, context: ModelContext) throws -> (identity: String?, safe: Bool) {
        try evidence(records(RemoteWorkspaceJobRegistration.loadAll(task: task, owner: owner, context: context)))
    }

    private static func evidence(_ jobs: [(ReviewedWorkspaceSSHJob, RemoteWorkspaceJobRecord)]) throws -> (identity: String?, safe: Bool) {
        guard !jobs.isEmpty else { return (nil, true) }
        let digest = try identity(jobs.map(\.0))
        let safe = jobs.allSatisfy { identity, record in
            record.schemaVersion == RemoteWorkspaceJobRecord.currentSchemaVersion && record.launchPermit == .withdrawn && record.launchFence == .cancelledBeforeStart &&
                identity.status == .cancelled && record.cancellationRequestedAt != nil && record.launch == nil && identity.reachable
        }
        return (digest, safe)
    }

    /// `inventory` and `releaseEvidence` from one read of the job records, for
    /// the release rule, which needs both on every pass that asks it.
    static func releaseInventory(task: AgentTask, owner: RuntimeExecutionOwnerRecord,
                                 context: ModelContext) throws -> (jobs: [ReviewedWorkspaceSSHJob], identity: String?) {
        let found = try records(RemoteWorkspaceJobRegistration.loadAll(task: task, owner: owner, context: context))
        let jobs = found.map(\.0).sorted { ($0.executionID, $0.jobID) < ($1.executionID, $1.jobID) }
        return (jobs, try evidence(found).identity)
    }

    /// Every SSH job of the owner's unreleased executions is found and has
    /// ended. A set an execution recorded at its exit must still be that set: a
    /// missing or replaced record is not an ended job. The walk stops at a
    /// released execution, as the release rule's does.
    static func allEnded(task: AgentTask, owner: RuntimeExecutionOwnerRecord, context: ModelContext) throws -> Bool {
        let retained = try RuntimeExecutionOwner.store(in: context).retainedExecutions(of: owner)
        let held = [owner] + retained.prefix { $0.resourcesReleased != true }
        let ids = Set(held.map(\.executionID.uuidString))
        guard try inventory(task: task, context: context).allSatisfy({ !ids.contains($0.executionID) || $0.status.isTerminal }) else { return false }
        guard held.contains(where: { $0.pendingSSHJobSetDigest != nil }) else { return true }
        let identities = try lineageIdentities(task: task, owner: owner, context: context)
        return held.allSatisfy { $0.pendingSSHJobSetDigest == nil || identities[$0.executionID] == $0.pendingSSHJobSetDigest }
    }

    private static func identity(_ jobs: [ReviewedWorkspaceSSHJob]) throws -> String {
        let identities = jobs.map { [$0.executionID, $0.jobID, $0.nonce] }.sorted { $0.lexicographicallyPrecedes($1) }
        return SHA256.hash(data: try JSONEncoder().encode(identities)).map { String(format: "%02x", $0) }.joined()
    }

    /// For every execution of the owner's lineage, the identity
    /// `releaseEvidence(task:owner:)` gives with that execution as owner (its
    /// own jobs and those of what it retained), from one read of the records.
    /// An execution whose lineage has no jobs is absent.
    static func lineageIdentities(task: AgentTask, owner: RuntimeExecutionOwnerRecord, context: ModelContext) throws -> [UUID: String] {
        let executions = [owner] + (try RuntimeExecutionOwner.store(in: context).retainedExecutions(of: owner))
        let jobs = Dictionary(grouping: try records(RemoteWorkspaceJobRegistration.loadAll(task: task, owner: owner, context: context)).map(\.0),
                              by: \.executionID)
        // Oldest first: each execution's set is its predecessors' plus its own,
        // and a turn that added no jobs keeps the identity before it.
        var result: [UUID: String] = [:]
        var lineage: [ReviewedWorkspaceSSHJob] = []
        var current: String?
        for execution in executions.reversed() {
            if let own = jobs[execution.executionID.uuidString], !own.isEmpty {
                lineage += own
                current = try identity(lineage)
            }
            if let current { result[execution.executionID] = current }
        }
        return result
    }

    /// How the owner's jobs are named to a person, by job ID: the label the
    /// agent gave the job, when it gave one, and the connection it runs on.
    static func names(task: AgentTask, owner: RuntimeExecutionOwnerRecord, context: ModelContext) -> [String: (label: String?, host: String)] {
        let found = (try? records(RemoteWorkspaceJobRegistration.loadAll(task: task, owner: owner, context: context))) ?? []
        return Dictionary(found.map { ($0.1.jobID, ($0.1.label, $0.1.connectionName)) }, uniquingKeysWith: { first, _ in first })
    }

    static func check(_ jobs: [ReviewedWorkspaceSSHJob], reviewed: [ReviewedWorkspaceSSHJob]) throws {
        // Missing or replaced protected records cannot satisfy a saved decision.
        let missing = reviewed.filter { original in !jobs.contains(where: { original.identifies($0) }) }
        let blocking = jobs.filter { job in
            if job.status.isTerminal { return !job.reachable && reviewed.contains(where: { $0.identifies(job) }) }
            return !(reviewed.contains(where: { $0.identifies(job) }) && job.sealed)
        }
        let ids = Set((missing + blocking).map(\.jobID))
        if !ids.isEmpty { throw WorkspaceSSHWait.pending(Array(ids)) }
    }
}
