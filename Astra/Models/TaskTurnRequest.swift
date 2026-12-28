import Foundation
import SwiftData
import ASTRACore

/// The durable reason an execution request exists.
public enum TaskExecutionRequestKind: String, Codable, CaseIterable, Sendable {
    case initial
    case followUp = "follow_up"
    case retry
    case scheduled
    case planStep = "plan_step"
}

/// A typed, versioned snapshot of launch policy that must not change while a
/// request waits for admission. Runtime, model, and budget remain separate
/// queryable columns on `TaskTurnRequest`.
public struct TaskExecutionPolicySnapshotV1: Codable, Equatable, Sendable {
    public let version: Int
    /// Local row identity, never portable authority when importing a snapshot.
    /// Older requests omit it and require unambiguous task resolution.
    public let taskOwnerID: StoredModelID?
    public let reasoningEffort: String?
    public let runtimeExplicitlySelected: Bool
    public let maxTurns: Int
    public let isolationStrategyRawValue: String
    public let validationStrategyRawValue: String
    public let testCommand: String
    public let useAgentTeam: Bool
    public let teamSize: Int
    public let teamInstructions: String
    public let executionRootPath: String?
    public let executionEnvironmentSnapshotJSON: String?
    public let templateHooksJSON: String
    public let skillSnapshotsJSON: String
    public let runtimePermissionGrantsJSON: String?
    /// Optional for backward compatibility with V16 requests written before
    /// turn-scoped capability admission was introduced.
    public let turnIntentSnapshot: TaskTurnIntentSnapshot?
    /// The workspace's plugin activations at submission, so turning a plugin
    /// off, on or changing its settings while the request waits does not
    /// change what it runs with. Nil for requests written before activations
    /// were frozen, which keep reading the live workspace.
    public let pluginActivations: [PluginActivationRecord]?
    /// The library definitions of the plugins those activations turn on, as
    /// accepted at submission, so an Update while the request waits does not
    /// change its skills and tools. Nil when the submitter froze none (and
    /// for older requests): the launch reads the live library.
    public let pluginDefinitions: [PluginPackage]?
    /// The non-secret contents of the accounts those activations bind, so an
    /// account edited or deleted while the request waits does not change what
    /// it runs with. Nil for older requests, which read the live rows.
    public let pluginAccounts: [PluginAccountRecord]?
    /// Complete account inventory accepted by the submission service, including
    /// independent accounts. Nil preserves the older partial snapshot contract.
    public let accountInventory: TaskAccountInventorySnapshot?
    /// Accepted independent tool roles. Values and enablement remain live;
    /// this baseline prevents a later attachment from erasing an accepted role.
    /// Nil keeps older requests' conservative late-attachment pruning.
    public let standaloneToolIDs: [UUID]?
    /// The contents of the authored rows those activations name as
    /// overrides, so an override edited or deleted while the request waits
    /// does not change what it runs with. Nil for older requests, which read
    /// the live rows.
    public let pluginOverrides: PluginOverrideRecords?
    /// Independent authored selections, with complete accepted attachments.
    /// Nil is the legacy live-row contract; an empty array means none accepted.
    public let authoredSkills: [SkillLaunchRecord]?
    public let pendingLegacyPluginState: WorkspaceCapabilityActivation.PendingLegacyState?
    /// What Remove kept of the workspace's removed activations at
    /// submission: the only record keeping their override rows out of
    /// scope, which an Add while the request waits consumes. Nil for older
    /// requests, which read the live record.
    public let retiredPluginActivations: [RetiredPluginActivation]?

    public init(
        task: AgentTask,
        turnIntentSnapshot: TaskTurnIntentSnapshot? = nil,
        pluginDefinitions: [PluginPackage]? = nil,
        accountInventory: TaskAccountInventorySnapshot? = nil
    ) {
        version = 1
        taskOwnerID = (task.launchSourceTaskOwnerID
            ?? (task.persistentModelID.storeIdentifier == nil ? nil : task.persistentModelID)).map(StoredModelID.init)
        reasoningEffort = task.reasoningEffort
        runtimeExplicitlySelected = task.runtimeExplicitlySelected
        maxTurns = task.maxTurns
        isolationStrategyRawValue = task.isolationStrategy.rawValue
        validationStrategyRawValue = task.validationStrategy.rawValue
        testCommand = task.testCommand
        useAgentTeam = task.useAgentTeam
        teamSize = task.teamSize
        teamInstructions = task.teamInstructions
        executionRootPath = task.executionRootPath
        executionEnvironmentSnapshotJSON = task.executionEnvironmentSnapshotJSON
        templateHooksJSON = task.templateHooksJSON
        skillSnapshotsJSON = task.skillSnapshotsJSON
        runtimePermissionGrantsJSON = task.runtimePermissionGrantsJSON
        self.turnIntentSnapshot = turnIntentSnapshot
        pluginActivations = task.workspace.map { workspace in
            WorkspaceCapabilityActivation.activations(of: workspace).map { PluginActivationRecord.forLaunch($0, in: workspace) }
        }
        self.accountInventory = accountInventory
        standaloneToolIDs = TaskStandaloneToolRoles.capture(for: task)
        self.pluginDefinitions = pluginDefinitions
        pluginAccounts = task.workspace.map(PluginAccountRecord.boundAccounts(of:))
        pluginOverrides = task.workspace.map(PluginOverrideRecords.init(workspace:))
        authoredSkills = SkillLaunchRecord.captureAuthored(for: task)
        pendingLegacyPluginState = task.workspace.map(WorkspaceCapabilityActivation.pendingLegacyState(of:))
        retiredPluginActivations = task.workspace.map(WorkspaceCapabilityActivation.retiredActivations(of:))
    }
}

public enum TaskExecutionResourceKind: String, Codable, CaseIterable, Sendable {
    case workspace
    case gitCommonDirectory = "git_common_directory"
    case browserSession = "browser_session"
    case docker
    case remoteDirectory = "remote_directory"
    case accountSession = "account_session"
    case nativeSession = "native_session"
}

public enum TaskExecutionResourceAccess: String, Codable, CaseIterable, Sendable {
    case shared
    case exclusive
}

/// A live reader accepts that another task may change files during its read.
/// Missing values preserve the original stable-reader/exclusive-writer policy.
public enum TaskResourceReadConsistency: String, Codable, Sendable {
    case live
}

/// An immutable admission claim. Multiple claims allow the scheduler to admit
/// unrelated work instead of collapsing all safety decisions into one
/// workspace-wide write lock.
public struct TaskExecutionResourceClaim: Codable, Equatable, Hashable, Sendable {
    public let kind: TaskExecutionResourceKind
    public let key: String
    public let access: TaskExecutionResourceAccess
    public let readConsistency: TaskResourceReadConsistency?

    public init(kind: TaskExecutionResourceKind, key: String, access: TaskExecutionResourceAccess,
                readConsistency: TaskResourceReadConsistency? = nil) {
        self.kind = kind
        self.key = key
        self.access = access
        self.readConsistency = readConsistency
    }
}

/// Durable admission state for one execution request.
///
/// The source intent remains an append-only `TaskEvent`. This record owns only
/// the execution/admission lifecycle so initial runs, follow-ups, retries,
/// scheduled runs, and plan steps remain visible and recoverable while waiting.
public enum TaskTurnRequestState: String, Codable, CaseIterable, Sendable {
    case waitingForWorker = "waiting_for_worker"
    case waitingForResource = "waiting_for_resource"
    case admitted
    case running
    case completed
    case failed
    case cancelled

    public var isTerminal: Bool {
        switch self {
        case .completed, .failed, .cancelled:
            true
        case .waitingForWorker, .waitingForResource, .admitted, .running:
            false
        }
    }

    public var isActive: Bool { !isTerminal }
}

/// A bounded, Sendable projection suitable for queue and presentation code.
/// Consumers should reload the model before attempting a state transition.
public struct TaskTurnRequestSnapshot: Codable, Equatable, Sendable {
    public let id: UUID
    public let taskID: UUID
    public let messageEventID: UUID
    public let runID: UUID?
    public let sequence: Int
    public let state: TaskTurnRequestState
    public let submittedAt: Date
    public let admittedAt: Date?
    public let startedAt: Date?
    public let terminalAt: Date?
    public let terminalReason: String?
    public let blockingTaskID: UUID?
    public let blockerSummary: String?
    public let kind: TaskExecutionRequestKind
    public let runtimeIDSnapshot: String?
    public let modelSnapshot: String?
    public let tokenBudgetSnapshot: Int?
    public var executionPolicySnapshotJSON: String?
    public let resourceClaimsJSON: String
}

@Model
public final class TaskTurnRequest {
    public var id: UUID
    /// The owning task, stored as a scalar id rather than a SwiftData
    /// relationship. A to-one relationship to `AgentTask` would force SwiftData
    /// to synthesize an inverse on `AgentTask`, mutating the shipped V14 task
    /// entity and breaking the V14→V15 lightweight migration of populated
    /// stores (a hard CoreData abort). The scalar keeps V15 a genuinely
    /// additive new-entity migration — the invariant this record's repository
    /// comment already promised. Mirrors `TaskExternalOperation.taskID`.
    public var taskID: UUID
    /// Stable reference to the append-only source event. V15 supported only a
    /// `user.message`; V16 retains the column while allowing any typed event.
    public var messageEventID: UUID
    /// Set by queue admission. The run remains owned by `AgentTask.runs`.
    public var runID: UUID?
    /// Strictly increasing per task, assigned at durable submission time.
    public var sequence: Int
    public var stateRawValue: String
    public var submittedAt: Date
    public var admittedAt: Date?
    public var startedAt: Date?
    public var terminalAt: Date?
    public var terminalReason: String?
    /// Local diagnostic metadata. Never use this field as a lock authority.
    public var blockingTaskID: UUID?
    public var blockerSummary: String?
    /// Defaults to follow-up so canonical V15 rows migrate without inventing a
    /// new initial/scheduled/retry origin they never recorded.
    public var kindRawValue: String = TaskExecutionRequestKind.followUp.rawValue
    /// Nil is reserved for rows migrated from V15, whose launch configuration
    /// was not captured at submission time. Every V16 submission initializes
    /// these immutable snapshots.
    public var runtimeIDSnapshot: String?
    public var modelSnapshot: String?
    public var tokenBudgetSnapshot: Int?
    public var executionPolicySnapshotJSON: String?
    public var resourceClaimsJSON: String = "[]"

    public init(
        task: AgentTask,
        messageEventID: UUID,
        sequence: Int,
        kind: TaskExecutionRequestKind = .followUp,
        resourceClaims: [TaskExecutionResourceClaim] = [],
        turnIntentSnapshot: TaskTurnIntentSnapshot? = nil,
        pluginDefinitions: [PluginPackage]? = nil,
        accountInventory: TaskAccountInventorySnapshot? = nil,
        state: TaskTurnRequestState = .waitingForWorker,
        submittedAt: Date = Date()
    ) {
        self.id = UUID()
        self.taskID = task.id
        self.messageEventID = messageEventID
        self.runID = nil
        self.sequence = sequence
        self.stateRawValue = state.rawValue
        self.submittedAt = submittedAt
        self.admittedAt = nil
        self.startedAt = nil
        self.terminalAt = nil
        self.terminalReason = nil
        self.blockingTaskID = nil
        self.blockerSummary = nil
        self.kindRawValue = kind.rawValue
        // Fall back to the task's resolved runtime when the raw field is nil
        // (e.g. tasks created before runtimeID was persisted explicitly), so
        // TaskExecutionLaunchSnapshotApplicator's fail-closed nil check never
        // spuriously discards an otherwise-valid launch snapshot.
        self.runtimeIDSnapshot = task.runtimeID ?? task.resolvedRuntimeID.rawValue
        self.modelSnapshot = task.model
        self.tokenBudgetSnapshot = task.tokenBudget
        self.executionPolicySnapshotJSON = Self.encode(TaskExecutionPolicySnapshotV1(
            task: task,
            turnIntentSnapshot: turnIntentSnapshot,
            pluginDefinitions: pluginDefinitions,
            accountInventory: accountInventory
        ))
        self.resourceClaimsJSON = TaskExecutionResourceClaimSet(claims: resourceClaims).encodedJSON() ?? "[]"
    }

    /// Import the immutable owner ledger without submitting or admitting work.
    public convenience init(snapshot: TaskTurnRequestSnapshot, task: AgentTask) {
        self.init(task: task, messageEventID: snapshot.messageEventID, sequence: snapshot.sequence,
                  kind: snapshot.kind, state: snapshot.state, submittedAt: snapshot.submittedAt)
        id = snapshot.id
        runID = snapshot.runID
        admittedAt = snapshot.admittedAt
        startedAt = snapshot.startedAt
        terminalAt = snapshot.terminalAt
        terminalReason = snapshot.terminalReason
        blockingTaskID = snapshot.blockingTaskID
        blockerSummary = snapshot.blockerSummary
        runtimeIDSnapshot = snapshot.runtimeIDSnapshot
        modelSnapshot = snapshot.modelSnapshot
        tokenBudgetSnapshot = snapshot.tokenBudgetSnapshot
        executionPolicySnapshotJSON = snapshot.executionPolicySnapshotJSON
        executionPolicySnapshotJSON = TaskTurnOwnerBinding.rebinding(
            executionPolicySnapshotJSON, to: task
        )
        resourceClaimsJSON = snapshot.resourceClaimsJSON
    }

    public var state: TaskTurnRequestState {
        get { TaskTurnRequestState(rawValue: stateRawValue) ?? .failed }
        set { stateRawValue = newValue.rawValue }
    }

    public var kind: TaskExecutionRequestKind {
        get { TaskExecutionRequestKind(rawValue: kindRawValue) ?? .followUp }
        set { kindRawValue = newValue.rawValue }
    }

    /// Compatibility alias: V15 named this scalar after its only supported
    /// source event (`user.message`). V16 allows any typed TaskEvent to own the
    /// request while retaining the on-disk column for lightweight migration.
    public var sourceEventID: UUID { messageEventID }

    public var hasLegacyExecutionPolicy: Bool {
        runtimeIDSnapshot == nil && modelSnapshot == nil && tokenBudgetSnapshot == nil
            && TaskTurnOwnerBinding.isLegacyPolicy(executionPolicySnapshotJSON)
    }

    public var executionPolicySnapshot: TaskExecutionPolicySnapshotV1? {
        Self.decode(TaskExecutionPolicySnapshotV1.self, from: executionPolicySnapshotJSON)
    }

    /// The frozen claims with the version of the rules that wrote them: the
    /// envelope `TaskExecutionResourceClaimSet` writes, or a bare array from
    /// before it. Nil means they cannot be read.
    public var decodedResourceClaimSet: TaskExecutionResourceClaimSet? {
        TaskExecutionResourceClaimSet.decode(resourceClaimsJSON)
    }

    /// Nil means the frozen claims cannot be read, not a legacy empty claim
    /// set. Execution and ownership inference must reject that ambiguity.
    /// A successfully decoded empty array retains legacy exclusive admission.
    public var decodedResourceClaims: [TaskExecutionResourceClaim]? {
        decodedResourceClaimSet?.claims
    }

    /// Compatibility projection for scheduling, whose empty-claim fallback
    /// retains an exclusive lease. It does not authorize runtime execution.
    public var resourceClaims: [TaskExecutionResourceClaim] {
        decodedResourceClaims ?? []
    }

    public var snapshot: TaskTurnRequestSnapshot {
        TaskTurnRequestSnapshot(
            id: id,
            taskID: taskID,
            messageEventID: messageEventID,
            runID: runID,
            sequence: sequence,
            state: state,
            submittedAt: submittedAt,
            admittedAt: admittedAt,
            startedAt: startedAt,
            terminalAt: terminalAt,
            terminalReason: terminalReason,
            blockingTaskID: blockingTaskID,
            blockerSummary: blockerSummary,
            kind: kind,
            runtimeIDSnapshot: runtimeIDSnapshot,
            modelSnapshot: modelSnapshot,
            tokenBudgetSnapshot: tokenBudgetSnapshot,
            executionPolicySnapshotJSON: executionPolicySnapshotJSON,
            resourceClaimsJSON: resourceClaimsJSON
        )
    }

    private static func encode<T: Encodable>(_ value: T) -> String? {
        guard let data = try? JSONEncoder().encode(value) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private static func decode<T: Decodable>(_ type: T.Type, from json: String?) -> T? {
        guard let json, let data = json.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }
}
