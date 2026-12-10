import Foundation
import SwiftData
import ASTRAModels

/// One small, derived presentation model for durable turn admission.
///
/// `TaskTurnRequest` remains the persistent owner of a submission's lifecycle.
/// This value deliberately owns no mutable state: sidebar rows, the task dock,
/// and message chips all render the same projection of the durable requests.
struct TaskActivityPresentation: Equatable, Sendable {
    enum Kind: Hashable, Sendable {
        case idle
        case running
        case waitingForWorker
        case waitingForResource
        case starting
    }

    let taskID: UUID
    let kind: Kind
    let request: TaskTurnRequestSnapshot?
    /// The earliest still-waiting follow-up, even when the row itself
    /// presents as running (send-while-running). The scoped
    /// "cancel queued message" affordance keys off this: while a run is
    /// active the only status-gated stop cancels the run and every request,
    /// so a queued follow-up must stay individually retractable here.
    let waitingRequest: TaskTurnRequestSnapshot?

    init(
        taskID: UUID,
        kind: Kind,
        request: TaskTurnRequestSnapshot?,
        waitingRequest: TaskTurnRequestSnapshot? = nil
    ) {
        self.taskID = taskID
        self.kind = kind
        self.request = request
        self.waitingRequest = waitingRequest
    }

    var isWaiting: Bool {
        switch kind {
        case .waitingForWorker, .waitingForResource, .starting:
            true
        case .idle, .running:
            false
        }
    }

    var isRunning: Bool { kind == .running }

    /// Waiting is an operational state, not quiet historical metadata. Keep
    /// it visible in the sidebar alongside an actively running task.
    var showsPersistentSidebarGlyph: Bool { isWaiting || isRunning }

    var sidebarSystemImage: String? {
        switch kind {
        case .idle: return nil
        case .running: return "arrow.triangle.2.circlepath"
        case .waitingForWorker: return "clock"
        case .waitingForResource: return "lock.clock"
        case .starting: return "play.circle"
        }
    }

    var sidebarDescription: String? {
        switch kind {
        case .idle: return nil
        case .running: return "Running"
        case .waitingForWorker: return "Waiting for a worker"
        case .waitingForResource:
            return request?.blockerSummary?.isEmpty == false
                ? "Waiting for resource: \(request?.blockerSummary ?? "")"
                : "Waiting for resource"
        case .starting: return "Starting"
        }
    }

    /// The one-line row subtitle is reserved for an actionable wait reason;
    /// running rows remain scan-first and use their spinner alone.
    var sidebarSubtitle: String? {
        switch kind {
        case .waitingForWorker:
            return "Waiting for worker"
        case .waitingForResource:
            return request?.blockerSummary?.isEmpty == false
                ? request?.blockerSummary
                : "Waiting for resource"
        case .starting:
            return "Starting"
        case .idle, .running:
            return nil
        }
    }

    var dockTitle: String? {
        switch kind {
        case .waitingForWorker: return "Waiting for a worker"
        case .waitingForResource:
            if request?.blockerSummary?.hasPrefix(RuntimeWorkspaceReviewWording.decisionPrefix) == true { return "Waiting for you" }
            return "Waiting for resource"
        case .starting: return "Starting task"
        case .running: return waitingRequest == nil ? nil : "Message queued"
        case .idle: return nil
        }
    }

    /// What the waiting request waits for, without the words the dock title
    /// already says when the wait is for the person.
    var blockerDetail: String? {
        guard let blocker = request?.blockerSummary, !blocker.isEmpty else { return nil }
        let prefix = RuntimeWorkspaceReviewWording.decisionPrefix
        return blocker.hasPrefix(prefix) ? String(blocker.dropFirst(prefix.count)) : blocker
    }

    var dockSummary: String? {
        switch kind {
        case .waitingForWorker:
            return "Your message is saved and will run when a worker is available."
        case .waitingForResource:
            if let blocker = blockerDetail {
                return "Your message is saved. \(blocker)"
            }
            return "Your message is saved and will run when this workspace is available."
        case .starting:
            return "Your message is saved. ASTRA is preparing the next run."
        case .running:
            return waitingRequest == nil
                ? nil
                : "Your message is saved and will run when the current run finishes."
        case .idle:
            return nil
        }
    }

    /// The request scoped cancellation (dock action and sidebar menu) targets.
    /// Waiting states ONLY, matching `TaskQueue.cancelTurnRequest`: an
    /// admitted or running request already belongs to a worker, so a stale
    /// click would mark it cancelled while the provider keeps executing.
    /// Running and starting rows therefore offer the earliest queued
    /// follow-up (if any), never their own request.
    var cancellableQueuedRequest: TaskTurnRequestSnapshot? {
        switch kind {
        case .waitingForWorker, .waitingForResource: return request
        case .running, .starting: return waitingRequest
        case .idle: return nil
        }
    }

    static func resolve(
        taskID: UUID,
        taskStatus: TaskStatus,
        requests: [TaskTurnRequestSnapshot]
    ) -> TaskActivityPresentation {
        let taskRequests = requests
            .filter { $0.taskID == taskID }
            .sorted { lhs, rhs in
                if lhs.sequence != rhs.sequence { return lhs.sequence < rhs.sequence }
                return lhs.submittedAt < rhs.submittedAt
            }

        let earliestWaiting = taskRequests.first {
            $0.state == .waitingForWorker || $0.state == .waitingForResource
        }
        if let running = taskRequests.first(where: { $0.state == .running }) {
            return Self(taskID: taskID, kind: .running, request: running, waitingRequest: earliestWaiting)
        }
        if taskStatus == .running {
            return Self(taskID: taskID, kind: .running, request: nil, waitingRequest: earliestWaiting)
        }
        if let admitted = taskRequests.first(where: { $0.state == .admitted }) {
            return Self(taskID: taskID, kind: .starting, request: admitted, waitingRequest: earliestWaiting)
        }
        if let resourceWait = taskRequests.first(where: { $0.state == .waitingForResource }) {
            return Self(taskID: taskID, kind: .waitingForResource, request: resourceWait, waitingRequest: resourceWait)
        }
        if let workerWait = taskRequests.first(where: { $0.state == .waitingForWorker }) {
            return Self(taskID: taskID, kind: .waitingForWorker, request: workerWait, waitingRequest: workerWait)
        }
        return Self(taskID: taskID, kind: .idle, request: nil)
    }

    /// One entry per task that is doing or awaiting work. An absent entry means
    /// idle, which is how every consumer already reads it: `SidebarTaskIndex`
    /// resolves a missing task with no requests, and the rows, menus and
    /// liveness counts treat `nil` as `.idle`.
    ///
    /// It has to be sparse. A full map carried an entry for every one of the
    /// production store's 1,576 tasks — 2.5 MB — and on the 2026-09-15 heap
    /// SwiftUI held 25 copies of it for diffing (63 MB, the largest object
    /// class in the process) while comparing the whole thing, including each
    /// `TaskTurnRequestSnapshot`'s JSON strings, on every graph update.
    static func requestsByOwner(tasks: [AgentTask], requests: [TaskTurnRequest]) -> [PersistentIdentifier: [TaskTurnRequest]] {
        requestsByOwner(requests: requests) { taskIDs in tasks.filter { !$0.isDeleted && taskIDs.contains($0.id) } }
    }

    /// `requestsByOwner(tasks:requests:)`, asking `candidates` only for the
    /// rows carrying a portable ID the requests name, and not at all when
    /// there are no requests. The resolver consults no other row. The
    /// sidebar's body runs this on every pass; grouping all of its tasks
    /// there read every row's `id` each time to answer for the few that
    /// have a live request.
    static func requestsByOwner(
        requests: [TaskTurnRequest],
        candidates: (Set<UUID>) -> [AgentTask]
    ) -> [PersistentIdentifier: [TaskTurnRequest]] {
        guard !requests.isEmpty else { return [:] }
        var resolver = TaskTurnRequestOwnership.Resolver(candidates: candidates(Set(requests.map(\.taskID))))
        var result: [PersistentIdentifier: [TaskTurnRequest]] = [:]
        for request in requests {
            guard let task = resolver.resolve(request) else { continue }
            result[task.persistentModelID, default: []].append(request)
        }
        return result
    }

    static func resolveByOwner(tasks: [AgentTask], requests: [TaskTurnRequest]) -> [PersistentIdentifier: TaskActivityPresentation] {
        resolveByOwner(tasks: tasks, owned: requestsByOwner(tasks: tasks, requests: requests))
    }

    static func resolveByOwner(tasks: [AgentTask], owned: [PersistentIdentifier: [TaskTurnRequest]]) -> [PersistentIdentifier: TaskActivityPresentation] {
        var result: [PersistentIdentifier: TaskActivityPresentation] = [:]
        for task in tasks where task.status == .running || owned[task.persistentModelID] != nil {
            let activity = resolve(taskID: task.id, taskStatus: task.status,
                requests: (owned[task.persistentModelID] ?? []).map(\.snapshot))
            if activity.kind != .idle { result[task.persistentModelID] = activity }
        }
        return result
    }

    static func resolveByTaskID(
        tasks: [AgentTask],
        requests: [TaskTurnRequestSnapshot]
    ) -> [UUID: TaskActivityPresentation] {
        // Group once so each task's `resolve` call filters only its own
        // slice — passing the full array to every call made this
        // O(tasks × requests) in the sidebar, which recomputes on every body
        // re-render.
        let requestsByTaskID = Dictionary(grouping: requests, by: \.taskID)
        var activities: [UUID: TaskActivityPresentation] = [:]
        for task in tasks {
            let taskRequests = requestsByTaskID[task.id] ?? []
            let status = task.status
            // `resolve` only leaves idle for a running status or a live request.
            guard status == .running || !taskRequests.isEmpty else { continue }
            let activity = resolve(taskID: task.id, taskStatus: status, requests: taskRequests)
            guard activity.kind != .idle else { continue }
            activities[task.id] = activity
        }
        return activities
    }
}

/// A message-level view of the same durable request. `messageEventID` is the
/// identity boundary: duplicate text, matching timestamps, and refresh order
/// cannot cause a chip to attach to the wrong bubble.
struct TaskTurnMessageLifecyclePresentation: Equatable, Sendable {
    let requestID: UUID
    private static func terminalDetail(_ reason: String?) -> String? {
        switch reason {
        case "task_owner_unresolved": "ASTRA cannot identify which imported copy owns this saved request. No new execution was started. Send a new message in the intended copy."
        case "launch_policy_unreadable": "The saved launch settings could not be read. No new execution was started; send a new request with the intended settings."
        default: TaskWorkspaceConsultationAvailability.terminalDetail(forReason: reason) ?? reason
        }
    }

    let messageEventID: UUID
    let state: TaskTurnRequestState
    let title: String
    let detail: String?
    let systemImage: String

    var isVisible: Bool { state != .completed }

    var accessibilityLabel: String {
        if let detail, !detail.isEmpty { return "\(title). \(detail)" }
        return title
    }

    static func resolve(
        messageEventID: UUID,
        requests: [TaskTurnRequestSnapshot]
    ) -> TaskTurnMessageLifecyclePresentation? {
        guard let request = requests
            .filter({ $0.messageEventID == messageEventID })
            .max(by: { lhs, rhs in
                if lhs.sequence != rhs.sequence { return lhs.sequence < rhs.sequence }
                return lhs.submittedAt < rhs.submittedAt
            }) else {
            return nil
        }

        switch request.state {
        case .waitingForWorker:
            return Self(
                requestID: request.id,
                messageEventID: request.messageEventID,
                state: request.state,
                title: "Queued",
                detail: "Waiting for a worker",
                systemImage: "clock"
            )
        case .waitingForResource:
            return Self(
                requestID: request.id,
                messageEventID: request.messageEventID,
                state: request.state,
                title: "Waiting for resource",
                detail: request.blockerSummary,
                systemImage: "lock.clock"
            )
        case .admitted:
            return Self(
                requestID: request.id,
                messageEventID: request.messageEventID,
                state: request.state,
                title: "Starting",
                detail: nil,
                systemImage: "play.circle"
            )
        case .running:
            return Self(
                requestID: request.id,
                messageEventID: request.messageEventID,
                state: request.state,
                title: "Running",
                detail: nil,
                systemImage: "arrow.triangle.2.circlepath"
            )
        case .completed:
            return Self(
                requestID: request.id,
                messageEventID: request.messageEventID,
                state: request.state,
                title: "Completed",
                detail: nil,
                systemImage: "checkmark.circle"
            )
        case .failed:
            // "Couldn't start" is reserved for pre-runtime admission failures.
            // A request that reached .running (startedAt set) performed real
            // work — possibly with partial changes — before failing, and must
            // not be reported as never having begun.
            let ranBeforeFailing = request.startedAt != nil
            return Self(
                requestID: request.id,
                messageEventID: request.messageEventID,
                state: request.state,
                title: ranBeforeFailing ? "Run failed" : "Couldn’t start",
                detail: terminalDetail(request.terminalReason),
                systemImage: "exclamationmark.triangle"
            )
        case .cancelled:
            return Self(
                requestID: request.id,
                messageEventID: request.messageEventID,
                state: request.state,
                title: "Cancelled",
                detail: terminalDetail(request.terminalReason),
                systemImage: "minus.circle"
            )
        }
    }
}
