import Foundation
import SwiftData
import ASTRACore

public enum TaskStatus: String, Codable, CaseIterable, Sendable {
    case draft
    case queued
    case running
    case pendingUser = "pending_user"
    case completed
    case failed
    case cancelled
    case budgetExceeded = "budget_exceeded"
}

public enum IsolationStrategy: String, Codable, CaseIterable, Sendable {
    case sameDirectory = "same_directory"
    case gitBranch = "git_branch"
    case copy
}

public enum ValidationStrategy: String, Codable, CaseIterable, Sendable {
    case manual
    case runTests = "run_tests"
    case aiCheck = "ai_check"
}

@Model
public final class AgentTask {
    /// Provenance of an unmanaged launch view, copied only from its source.
    /// Never persisted or exported; a restored/imported task owns its own row.
    @Transient public var launchSourceTaskOwnerID: PersistentIdentifier? = nil
    public var id: UUID
    public var title: String
    public var goal: String
    public var inputs: [String]
    public var constraints: [String]
    public var acceptanceCriteria: [String]
    public var status: TaskStatus
    public var workspace: Workspace?
    public var isolationStrategy: IsolationStrategy
    public var validationStrategy: ValidationStrategy
    public var tokenBudget: Int
    public var tokensUsed: Int
    public var model: String
    /// The user's chosen reasoning-effort label for `model`, when the
    /// runtime/model combination supports one (currently Codex only). Nil
    /// means no override — the provider's own default applies. Values are
    /// whatever the provider's own catalog reports (e.g. Codex's per-model
    /// `supportedReasoningEfforts`), not a fixed enum, since supported labels
    /// vary by model and provider version.
    public var reasoningEffort: String?
    public var runtimeID: String?
    /// True when the current `runtimeID` was set by the user explicitly
    /// picking a runtime in the composer (`task_runtime_changed`), as opposed
    /// to being assigned by task creation or an automatic compatibility
    /// reroute. `AgentRuntimeLaunchRuntimeResolver` uses this to decide
    /// whether an incompatible runtime should be rerouted silently or
    /// reported as an up-front, actionable block that respects the user's
    /// choice instead of overriding it.
    public var runtimeExplicitlySelected: Bool = false
    public var testCommand: String
    public var costUSD: Double
    /// Manual ordering slot for the board's Queued lane. Nothing in the app
    /// offers a way to set it: `TaskCorrectiveWorkService` is its only non-zero
    /// writer, so real stores hold 0 for every row.
    ///
    /// Never use this as a SwiftData `sort:` key. It has no `#Index`, so
    /// ordering on it makes SQLite build a temp B-tree and spill the entire
    /// result set — `goal` blobs included — to disk on every fetch, for a sort
    /// that produces nothing. `KanbanCategory.sortedTasks` reads it in memory
    /// with an `updatedAt` tiebreaker instead.
    public var queuePosition: Int
    public var sessionId: String?
    public var chainedGoal: String          // If set, auto-creates a follow-up task on completion
    public var chainedFromID: UUID?         // ID of the task that spawned this one
    public var forkedFromID: UUID?          // ID of the source task this was forked from
    public var forkedAtRunIndex: Int        // Index of the run at the fork point (0-based)
    public var draftMessages: String        // JSON-encoded conversation for draft tasks
    public var maxTurns: Int               // 0 = unlimited
    // Agent Teams
    public var useAgentTeam: Bool
    public var teamSize: Int
    public var teamInstructions: String
    public var templateID: UUID?          // TaskTemplate this task was created from
    public var templateHooksJSON: String   // Hooks to inject during execution (from template)
    public var originScheduleID: UUID?    // Schedule that spawned this task (for result routing)
    public var skillSnapshotsJSON: String  // JSON-encoded task-time skill definitions for durable history
    public var isPinned: Bool
    public var isDone: Bool
    public var unreadAt: Date?
    /// The code root this thread is pinned to for its entire life, captured at
    /// creation time. `nil` means resolve from the workspace as before. A
    /// non-nil value is the absolute path of a git worktree, so resuming this
    /// thread always lands in the same checkout regardless of how the
    /// workspace's active location later changes.
    public var executionRootPath: String?
    /// JSON-encoded immutable execution environment for this thread. Nil means
    /// host unless the first run snapshots the workspace default.
    public var executionEnvironmentSnapshotJSON: String?
    /// JSON-encoded runtime permission requests that are currently open for
    /// user action. Events remain the audit trail; this field owns live state.
    public var runtimePermissionOpenRequestsJSON: String?
    /// JSON-encoded task-scoped runtime permission grants approved for reuse.
    /// Events remain the audit trail; this field owns replay decisions.
    public var runtimePermissionGrantsJSON: String?
    /// Stable raw value for the last shelf the user explicitly chose for this
    /// task. This is task-owned durable state; transient panel visibility stays
    /// in the presentation model. Nil means no shelf should be restored.
    public var rememberedWorkspaceCanvasItemRawValue: String?
    public var createdAt: Date
    public var updatedAt: Date
    public var completedAt: Date?

    @Relationship(deleteRule: .cascade, inverse: \TaskRun.task)
    public var runs: [TaskRun] = []

    /// Events attached while the task has no model context: a launch copy, a
    /// preview, a task that is not inserted yet. Never persisted. `events`
    /// reads and writes these for such a task; `TaskEventOwnership` stores
    /// them once the task is.
    @Transient public internal(set) var detachedEvents: [TaskEvent] = []

    /// The detached events that still point at this task. One moved to
    /// another task since it was listed here belongs to that task now.
    var ownedDetachedEvents: [TaskEvent] {
        detachedEvents.filter { $0.task === self }
    }

    /// Set on a launch copy whose source history could not be read. The copy's
    /// empty list is then not an answer: a checked read of it throws, so a
    /// rule that must not act on a failed read (the launch's own permission
    /// level, say) resolves restrictively instead of finding no choice.
    @Transient public var launchHistoryUnreadable = false
    /// The stored rows behind `events` as last read. Owned by
    /// `TaskEventOwnership`, which checks it against the store on every read.
    @Transient var storedHistory: TaskStoredHistory? = nil

    @Relationship(deleteRule: .cascade, inverse: \Artifact.task)
    public var artifacts: [Artifact] = []

    @Relationship
    public var skills: [Skill] = []

    public init(
        title: String,
        goal: String,
        workspace: Workspace? = nil,
        tokenBudget: Int = TaskExecutionDefaults.tokenBudget,
        model: String = TaskExecutionDefaults.model,
        runtime: AgentRuntimeID = TaskExecutionDefaults.runtime,
        isolationStrategy: IsolationStrategy = .sameDirectory,
        validationStrategy: ValidationStrategy = .manual
    ) {
        self.id = UUID()
        self.title = title
        self.goal = goal
        self.inputs = []
        self.constraints = []
        self.acceptanceCriteria = []
        self.status = .draft
        self.workspace = workspace
        self.isolationStrategy = isolationStrategy
        self.validationStrategy = validationStrategy
        self.tokenBudget = tokenBudget
        self.tokensUsed = 0
        self.model = model
        self.runtimeID = runtime.rawValue
        self.testCommand = ""
        self.costUSD = 0
        self.queuePosition = 0
        self.chainedGoal = ""
        self.forkedAtRunIndex = 0
        self.draftMessages = ""
        self.maxTurns = 0
        self.useAgentTeam = false
        self.teamSize = 3
        self.teamInstructions = ""
        self.templateHooksJSON = ""
        self.skillSnapshotsJSON = "[]"
        self.isPinned = false
        self.isDone = false
        self.unreadAt = nil
        // Pin the thread to the workspace's active code location at creation so
        // it always runs in the same checkout/repository, even if the workspace
        // later switches its default. A checkout that worktree cleanup is
        // removing is never adopted.
        let activeCheckout = workspace?.isUsingWorktree == true ? workspace?.activeWorkingPath : nil
        self.executionRootPath = TaskWorktreeCheckoutReservation.isReserved(activeCheckout) ? nil : activeCheckout
        self.executionEnvironmentSnapshotJSON = ExecutionEnvironmentStore.encodeSnapshot(
            ExecutionEnvironmentStore.decode(workspace?.activeExecutionEnvironmentJSON)
        )
        self.runtimePermissionOpenRequestsJSON = "[]"
        self.runtimePermissionGrantsJSON = "[]"
        self.rememberedWorkspaceCanvasItemRawValue = nil
        self.createdAt = Date()
        self.updatedAt = Date()
        TaskEventOwnership.activate()
    }

    public var resolvedRuntimeID: AgentRuntimeID {
        AgentRuntimeID(rawValue: runtimeID ?? "") ?? TaskExecutionDefaults.runtime
    }

    public var skillSnapshots: [SkillSnapshotConfig] {
        get {
            guard let data = skillSnapshotsJSON.data(using: .utf8) else { return [] }
            return (try? JSONDecoder().decode([SkillSnapshotConfig].self, from: data)) ?? []
        }
        set {
            guard let data = try? JSONEncoder().encode(newValue),
                  let json = String(data: data, encoding: .utf8) else {
                return
            }
            skillSnapshotsJSON = json
        }
    }

    public var isForked: Bool { forkedFromID != nil }

    public var hasProviderSession: Bool {
        sessionId?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
    }

    @MainActor
    public static func fork(
        from source: AgentTask,
        upToRun targetRun: TaskRun,
        options: TaskForkOptions = TaskForkOptions(),
        in context: ModelContext
    ) throws -> AgentTask {
        try AgentTaskForkService.fork(from: source, upToRun: targetRun, options: options, in: context)
    }

    public var isTerminal: Bool {
        [.completed, .failed, .cancelled, .budgetExceeded].contains(status)
    }

    public var shouldShowUnread: Bool {
        unreadAt != nil
    }

    public func markUnreadForCurrentStatus(at date: Date = Date()) {
        if [.completed, .failed, .pendingUser, .budgetExceeded].contains(status) {
            unreadAt = date
        } else {
            unreadAt = nil
        }
    }

    public func markRead() {
        unreadAt = nil
    }

    public var latestRequestBudget: TaskRequestBudget? {
        runs.max(by: TaskRun.isChronologicallyOrdered).map { TaskRequestBudget(run: $0, task: self) }
    }

    public var budgetProgress: Double {
        if let budget = latestRequestBudget {
            return budget.progress
        }
        // Legacy imported summaries may have no retained run history.
        guard tokenBudget > 0 else { return 0 }
        return min(1.0, max(0, Double(tokensUsed) / Double(tokenBudget)))
    }

    /// The task's whole history. Prefer `TaskHistoryRead` for the rows a rule
    /// needs: this hands back every event the task ever had.
    ///
    /// The task does not store this list (schema V22). With a model context
    /// it is read from the store; see `TaskEventOwnership.history`. A task
    /// with none (a launch copy, a preview, a task not inserted yet) keeps
    /// its events in memory.
    public var events: [TaskEvent] {
        get {
            // An event's initializer stamps `updatedAt`, so a view that reads
            // the history is told when it grows, as it was by the list.
            _ = updatedAt
            return TaskHistoryRead.events(for: self)
        }
        set {
            guard let context = modelContext else {
                // As the stored list did: a row taken out loses its owner.
                let kept = Set(newValue.map(ObjectIdentifier.init))
                for event in detachedEvents where !kept.contains(ObjectIdentifier(event)) && event.task === self {
                    event.task = nil
                }
                for event in newValue where event.task !== self { event.task = self }
                detachedEvents = newValue
                return
            }
            let current = TaskHistoryRead.events(for: self)
            let kept = Set(newValue.map(ObjectIdentifier.init))
            let known = Set(current.map(ObjectIdentifier.init))
            for event in newValue where !known.contains(ObjectIdentifier(event)) {
                if event.task !== self { event.task = self }
                if event.modelContext == nil { context.insert(event) }
            }
            // The stored list cleared the owner of a row taken out of it and
            // left the row in the store; deleting it stays the caller's step.
            for event in current where !kept.contains(ObjectIdentifier(event)) {
                event.task = nil
            }
        }
    }

    public var threadMessageCount: Int {
        let messageCount = events.filter { event in
            event.type == "user.message" || event.type == "agent.response"
        }.count

        if messageCount > 0 {
            return messageCount
        }

        return Self.fallbackThreadMessageCount(forGoal: goal)
    }

    public static func fallbackThreadMessageCount(forGoal goal: String) -> Int {
        goal.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? 0 : 1
    }

    public var statusColor: String {
        TaskStatusPresentation.color(for: status.rawValue)
    }


    /// The skills a stored task in `workspace` may keep in `skills`: stored
    /// rows only, less the rows its activations name as overrides. A skill
    /// with no model context is derived (a plugin's projected skill or a
    /// launch copy); relating it to a stored task would make SwiftData insert
    /// it as a phantom row. An override row is stored, but pinning it would
    /// keep its plugin's behavior after the plugin is turned off or removed.
    /// Plugin skills reach a run through the workspace's activation, so
    /// leaving them out of the pin list loses nothing.
    public static func storableSkills(_ skills: [Skill], in workspace: Workspace?) -> [Skill] {
        let overriding = workspace.map(WorkspaceCapabilityActivation.overridingRowIDs(of:)) ?? []
        return skills.filter { $0.modelContext != nil && !overriding.contains($0.id) }
    }

}
