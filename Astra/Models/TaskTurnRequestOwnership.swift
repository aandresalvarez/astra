import Foundation
import SwiftData

/// Resolves submission authority from its durable local owner. UUID-only
/// ledgers remain readable only while they name exactly one candidate.
public enum TaskTurnRequestOwnership {
    /// A synchronous operation's derived lookup. Discard before awaiting or
    /// changing candidate/provenance rows; durable models remain authoritative.
    public struct Resolver {
        private let candidates: [UUID: [AgentTask]]
        private var checkedLegacy = Set<UUID>()
        private var legacyOwners: [UUID: AgentTask] = [:]
        private var storedIDs: [PersistentIdentifier: StoredModelID] = [:]

        public init(candidates: [AgentTask]) {
            self.candidates = Dictionary(grouping: candidates.filter { !$0.isDeleted }, by: \.id)
        }

        public mutating func resolve(_ request: TaskTurnRequest) -> AgentTask? {
            resolve(taskID: request.taskID, policy: request.executionPolicySnapshotJSON)
        }

        public mutating func resolve(_ request: TaskTurnRequestSnapshot) -> AgentTask? {
            resolve(taskID: request.taskID, policy: request.executionPolicySnapshotJSON)
        }

        /// `resolve`, throwing when the history that decides a legacy owner
        /// cannot be read, for a caller that would otherwise record the
        /// request as having no owner.
        public mutating func checkedResolve(_ request: TaskTurnRequest) throws -> AgentTask? {
            try checkedResolve(taskID: request.taskID, policy: request.executionPolicySnapshotJSON)
        }

        /// A legacy request belongs to the one task with its ID only if that
        /// task was not imported. When its history cannot be read, an empty
        /// answer would look like "not imported"; the request is then left
        /// without an owner, and asked again on the next call.
        private mutating func resolve(taskID: UUID, policy: String?) -> AgentTask? {
            (try? checkedResolve(taskID: taskID, policy: policy)) ?? nil
        }

        private mutating func checkedResolve(taskID: UUID, policy: String?) throws -> AgentTask? {
            let tasks = candidates[taskID] ?? []
            switch TaskTurnOwnerBinding(json: policy) {
            case .owner(let owner):
                for task in tasks where storedID(of: task) == owner { return task }
                return nil
            case .legacy:
                if !checkedLegacy.contains(taskID) {
                    if tasks.count == 1, let task = tasks.first, try TaskHistoryRead.checkedRecords(
                        for: task, ofTypes: [TaskEventTypes.Task.historyImported.rawValue]
                    ).isEmpty {
                        legacyOwners[taskID] = task
                    }
                    checkedLegacy.insert(taskID)
                }
                return legacyOwners[taskID]
            case .invalid: return nil
            }
        }

        /// Worked out once per task, however many requests name it.
        private mutating func storedID(of task: AgentTask) -> StoredModelID {
            let live = task.persistentModelID
            if let known = storedIDs[live] { return known }
            let stored = StoredModelID(live)
            storedIDs[live] = stored
            return stored
        }
    }

    public static func resolve(_ request: TaskTurnRequest, among candidates: [AgentTask]) -> AgentTask? {
        var resolver = Resolver(candidates: candidates)
        return resolver.resolve(request)
    }

    public static func resolve(_ request: TaskTurnRequestSnapshot, among candidates: [AgentTask]) -> AgentTask? {
        var resolver = Resolver(candidates: candidates)
        return resolver.resolve(request)
    }

    public static func candidates(taskID: UUID, in context: ModelContext) throws -> [AgentTask] {
        // Refreshing full parent rows before inserting a run-bound event can
        // discard an unsaved run's inverse at save. Resolve the same candidate
        // identities through this context without refreshing its loaded graph.
        // Pending duplicates and deletions still reach the existing Resolver.
        // On the main thread the stored identifiers are kept between saves
        // (`TaskTurnRequestOwnerCandidates`): an open task asks on every body
        // pass of its view, and no index serves the lookup.
        if Thread.isMainThread {
            return try TaskTurnRequestOwnerCandidates.candidates(taskID: taskID, in: context)
        }
        return try fetchedCandidates(taskID: taskID, in: context)
    }

    /// `candidates(taskID:in:)` asked of the store on every call, this
    /// context's pending changes included.
    static func fetchedCandidates(taskID: UUID, in context: ModelContext) throws -> [AgentTask] {
        let identifiers = try context.fetchIdentifiers(FetchDescriptor<AgentTask>(predicate: #Predicate { $0.id == taskID }))
        return try identifiers.map { identifier in
            guard let task = context.model(for: identifier) as? AgentTask else {
                throw CocoaError(.fileReadCorruptFile)
            }
            return task
        }
    }

    /// The candidates of several tasks in one lookup, resolved as
    /// `candidates(taskID:in:)` resolves one: by identity, without refreshing
    /// the context's loaded graph, pending duplicates and deletions included.
    ///
    /// No index serves a lookup by a task's portable ID, so each one walks
    /// the task table. A caller that goes over many tasks, as a workspace's
    /// mirror export does, asks here once instead of once per task.
    public static func candidates(
        taskIDs: [UUID], in context: ModelContext, batch: Int = candidateLookupBatch
    ) throws -> [AgentTask] {
        let wanted = Array(Set(taskIDs))
        let size = max(1, batch)
        var found: [AgentTask] = []
        // Bounded pieces keep each statement's ID list well inside what the
        // store accepts in one.
        for start in stride(from: 0, to: wanted.count, by: size) {
            let piece = Array(wanted[start..<min(start + size, wanted.count)])
            let identifiers = try context.fetchIdentifiers(
                FetchDescriptor<AgentTask>(predicate: #Predicate { piece.contains($0.id) }))
            for identifier in identifiers {
                guard let task = context.model(for: identifier) as? AgentTask else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                found.append(task)
            }
        }
        return found
    }

    public static let candidateLookupBatch = 500

    public static func resolve(_ request: TaskTurnRequest, in context: ModelContext) throws -> AgentTask? {
        resolve(request, among: try candidates(taskID: request.taskID, in: context))
    }

    /// `resolve(_:in:)`, also throwing when the history that decides a legacy
    /// owner cannot be read: nil then means the request has no owner.
    public static func checkedResolve(_ request: TaskTurnRequest, in context: ModelContext) throws -> AgentTask? {
        var resolver = Resolver(candidates: try candidates(taskID: request.taskID, in: context))
        return try resolver.checkedResolve(request)
    }

    public static func owned(_ requests: [TaskTurnRequest], by task: AgentTask, in context: ModelContext) throws -> [TaskTurnRequest] {
        // No request, no owner to look up. An open task's view asks for its
        // active requests on every body pass, and usually there are none.
        guard !requests.isEmpty else { return [] }
        var resolver = Resolver(candidates: try candidates(taskID: task.id, in: context))
        return owned(requests, by: task, resolver: &resolver)
    }

    /// `owned(_:by:in:)` against a resolver the caller already holds, built
    /// from candidates that cover `task`.
    public static func owned(_ requests: [TaskTurnRequest], by task: AgentTask, resolver: inout Resolver) -> [TaskTurnRequest] {
        let owner = task.persistentModelID
        return requests.filter { resolver.resolve($0)?.persistentModelID == owner }
    }

    /// Import/delete must not turn an ambiguous old request into an executable
    /// request merely by changing the number of rows sharing its portable ID.
    /// This mutation is saved with the importing/deleting service transaction.
    public static func preserveLegacyBindings(taskID: UUID, in context: ModelContext) throws {
        let tasks = try candidates(taskID: taskID, in: context).filter { !$0.isDeleted }
        let requests = try context.fetch(FetchDescriptor<TaskTurnRequest>(predicate: #Predicate { $0.taskID == taskID }))
        var resolver = Resolver(candidates: tasks)
        for request in requests where TaskTurnOwnerBinding(json: request.executionPolicySnapshotJSON) == .legacy {
            // A history that cannot be read stops the import or deletion
            // here, rather than denying an owner that may exist.
            if let task = try resolver.checkedResolve(request), task.persistentModelID.storeIdentifier != nil {
                request.executionPolicySnapshotJSON = TaskTurnOwnerBinding.rebinding(
                    request.executionPolicySnapshotJSON ?? "{}", to: task)
            } else {
                // Preserve any existing launch policy, but permanently deny an
                // owner that cannot be identified. Never pick the first copy.
                var policy = request.executionPolicySnapshotJSON.flatMap { $0.data(using: .utf8) }
                    .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
                policy["taskOwnerID"] = NSNull()
                request.executionPolicySnapshotJSON = String(data: try JSONSerialization.data(withJSONObject: policy), encoding: .utf8)
                request.blockerSummary = "The saved request does not identify which imported copy owns it. Start a new request in the intended copy."
            }
        }
    }
}
