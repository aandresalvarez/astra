import Foundation
import ASTRAModels

/// A disposable projection for one synchronous context-state derive.
/// Fetch only the required types through the durable history reader; never
/// replace the full history, cache this across awaits, or use it for launch
/// snapshots, ownership, permissions or usage accounting.
struct TaskContextEventIndex {
    var userMessages: [TaskEvent] = []
    var assistantReplies: [TaskEvent] = []
    var blocking: [TaskEvent] = []
    var validation: [TaskEvent] = []
    var deliverableVerification: [TaskEvent] = []
    var validationContract: [TaskEvent] = []
    var validationAssertions: [TaskEvent] = []
    var handoffs: [TaskEvent] = []
    var corrective: [TaskEvent] = []
    /// `TaskPendingTurnMessageVisibility.pendingMessageEventIDs`, fetched once
    /// instead of once per user-message scan.
    var pendingTurnMessageIDs: Set<UUID> = []

    static let blockingTypes: Set<String> = [
        "error", "permission.denied", "permission.approval.requested", "budget.exceeded"
    ]
    static let userMessageTypes: Set<String> = ["user.message", TaskPlanConversationEventTypes.userMessage]
    static let assistantReplyTypes: Set<String> = [TaskPlanConversationEventTypes.assistantMessage, "agent.response"]
    /// Types `isValidationEvent` can accept; it still checks payload markers.
    static let validationTypes: Set<String> = [
        TaskValidationEventTypes.contractPassed,
        TaskValidationEventTypes.contractFailed,
        TaskValidationEventTypes.contractOverridden,
        TaskValidationEventTypes.commandNotRun,
        "task.completed",
        "error"
    ]
    static let deliverableVerificationTypes: Set<String> = [
        TaskDeliverableVerificationEventTypes.passed,
        TaskDeliverableVerificationEventTypes.reviewNeeded,
        TaskDeliverableVerificationEventTypes.failed
    ]
    static let validationContractTypes: Set<String> = [
        TaskValidationEventTypes.contractCreated,
        TaskValidationEventTypes.contractUpdated,
        TaskValidationEventTypes.contractPassed,
        TaskValidationEventTypes.contractFailed,
        TaskValidationEventTypes.contractOverridden
    ]
    static let validationAssertionTypes: Set<String> = [
        TaskValidationEventTypes.assertionDefined,
        TaskValidationEventTypes.assertionStarted,
        TaskValidationEventTypes.assertionPassed,
        TaskValidationEventTypes.assertionFailed,
        TaskValidationEventTypes.assertionSkipped,
        TaskValidationEventTypes.assertionReviewed
    ]
    static let handoffTypes: Set<String> = [TaskHandoffEventTypes.created, TaskHandoffEventTypes.updated]
    static let correctiveTypes: Set<String> = [
        TaskCorrectiveEventTypes.stepCreated,
        TaskCorrectiveEventTypes.stepApproved,
        TaskCorrectiveEventTypes.stepDismissed,
        TaskCorrectiveEventTypes.taskCreated
    ]

    @MainActor
    init(task: AgentTask) {
        self.init(events: TaskHistoryRead.events(for: task, ofTypes: Self.requiredTypes))
        pendingTurnMessageIDs = TaskPendingTurnMessageVisibility.pendingMessageEventIDs(for: task)
    }

    init(events: [TaskEvent]) {
        for event in events {
            guard let buckets = Self.bucketsByType[event.type] else { continue }
            for bucket in buckets {
                self[keyPath: bucket].append(event)
            }
        }
    }

    /// The reference the buckets must agree with: every bucket holds every
    /// event, which is exactly what each helper scanned before this index
    /// existed. Tests derive with both and require identical state.
    init(unbucketed events: [TaskEvent], pendingTurnMessageIDs: Set<UUID>) {
        for (_, bucket) in Self.bucketMembership {
            self[keyPath: bucket] = events
        }
        self.pendingTurnMessageIDs = pendingTurnMessageIDs
    }

    static func oldestFirst(_ lhs: TaskEvent, _ rhs: TaskEvent) -> Bool {
        lhs.timestamp == rhs.timestamp ? lhs.id.uuidString < rhs.id.uuidString : lhs.timestamp < rhs.timestamp
    }

    static func newestFirst(_ lhs: TaskEvent, _ rhs: TaskEvent) -> Bool { oldestFirst(rhs, lhs) }

    var orderedUserMessages: [TaskEventRecord] {
        userMessages.filter { Self.userMessageTypes.contains($0.type) }
            .map(TaskEventRecord.init(event:)).sorted(by: TaskEventRecord.isChronologicallyOrdered)
    }

    static let requiredTypes = Set(bucketMembership.flatMap { $0.types })

    private typealias Bucket = WritableKeyPath<TaskContextEventIndex, [TaskEvent]>

    private static let bucketMembership: [(types: Set<String>, bucket: Bucket)] = [
        (userMessageTypes, \.userMessages),
        (assistantReplyTypes, \.assistantReplies),
        (blockingTypes, \.blocking),
        (validationTypes, \.validation),
        (deliverableVerificationTypes, \.deliverableVerification),
        (validationContractTypes, \.validationContract),
        (validationAssertionTypes, \.validationAssertions),
        (handoffTypes, \.handoffs),
        (correctiveTypes, \.corrective)
    ]

    /// Every bucket an event type belongs to, so the pass costs one `type`
    /// read and one lookup per event. An event can land in several buckets:
    /// `error` is both blocking and a validation candidate.
    private static let bucketsByType: [String: [Bucket]] = {
        var result: [String: [Bucket]] = [:]
        for (types, bucket) in bucketMembership {
            for type in types {
                result[type, default: []].append(bucket)
            }
        }
        return result
    }()
}

extension Sequence where Element == TaskEvent {
    /// Sorted by `TaskContextEventIndex.newestFirst`, with each event's time
    /// and ID read once: the comparator reads two SwiftData properties of each
    /// side on every comparison. IDs are unique, so the order is the same.
    func sortedNewestFirst() -> [TaskEvent] {
        typealias Keyed = (event: TaskEvent, time: Date, id: String)
        let keyed: [Keyed] = map { event in (event: event, time: event.timestamp, id: event.id.uuidString) }
        let sorted: [Keyed] = keyed.sorted { (lhs: Keyed, rhs: Keyed) -> Bool in
            lhs.time == rhs.time ? rhs.id < lhs.id : rhs.time < lhs.time
        }
        return sorted.map { (item: Keyed) -> TaskEvent in item.event }
    }
}
