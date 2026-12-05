import Foundation
import SwiftData

/// Frozen V21 relationship graph: the shape production stores were written
/// with before a task stopped listing its events (V22). Generated from the
/// live classes as they stood at V21. SchemaVersionTests pins its digest to a
/// production V21 store. Never edit it.
public enum ASTRASchemaV21Models {
  @Model
  public final class Workspace {
    public var id: UUID = UUID()
    public var name: String = ""
    public var primaryPath: String = ""
    public var additionalPaths: [String] = []
    public var icon: String = "folder"
    public var instructions: String = ""
    public var lastUsedSkillNames: [String] = []
    public var enabledGlobalSkillIDs: [String] = []
    public var enabledGlobalConnectorIDs: [String] = []
    public var enabledGlobalToolIDs: [String] = []
    @Attribute(originalName: "enabledCapabilityIDs")
    public var legacyEnabledCapabilityIDs: [String] = []
    public var enabledPackIDs: [String] = []
    public var shelfVisibilityOverrideIDs: [String] = []
    public var shelfVisibilityOverrideValues: [Bool] = []
    public var memories: [String] = []
    @Attribute(originalName: "installedPluginIDs")
    public var legacyInstalledPluginIDs: [String] = []
    @Attribute(originalName: "installedPluginVersions")
    public var legacyInstalledPluginVersions: [String] = []
    public var defaultAccountServiceTypes: [String] = []
    public var defaultAccountConnectorIDs: [String] = []
    public var isStarred: Bool = false
    public var activeWorkingPath: String?
    public var activeExecutionEnvironmentJSON: String?
    public var retiredPluginActivationsJSON: String?
    public var createdAt: Date = Date()
    public var updatedAt: Date = Date()

    @Relationship(deleteRule: .cascade, inverse: \AgentTask.workspace)
    public var tasks: [AgentTask] = []

    @Relationship(deleteRule: .cascade, inverse: \Skill.workspace)
    public var skills: [Skill] = []

    @Relationship(deleteRule: .cascade, inverse: \Connector.workspace)
    public var connectors: [Connector] = []

    @Relationship(deleteRule: .cascade, inverse: \LocalTool.workspace)
    public var localTools: [LocalTool] = []

    @Relationship(deleteRule: .cascade, inverse: \TaskTemplate.workspace)
    public var templates: [TaskTemplate] = []

    @Relationship(deleteRule: .cascade, inverse: \TaskSchedule.workspace)
    public var schedules: [TaskSchedule] = []

    @Relationship(deleteRule: .cascade, inverse: \PluginActivation.workspace)
    public var pluginActivations: [PluginActivation] = []

    public init() {}
  }

  @Model
  public final class AgentTask {
    public var id: UUID = UUID()
    public var title: String = ""
    public var goal: String = ""
    public var inputs: [String] = []
    public var constraints: [String] = []
    public var acceptanceCriteria: [String] = []
    public var status: TaskStatus = TaskStatus.draft
    public var workspace: Workspace?
    public var isolationStrategy: IsolationStrategy = IsolationStrategy.sameDirectory
    public var validationStrategy: ValidationStrategy = ValidationStrategy.manual
    public var tokenBudget: Int = 50000
    public var tokensUsed: Int = 0
    public var model: String = "claude-sonnet-4-6"
    public var reasoningEffort: String?
    public var runtimeID: String?
    public var runtimeExplicitlySelected: Bool = false
    public var testCommand: String = ""
    public var costUSD: Double = 0
    public var queuePosition: Int = 0
    public var sessionId: String?
    public var chainedGoal: String = ""
    public var chainedFromID: UUID?
    public var forkedFromID: UUID?
    public var forkedAtRunIndex: Int = 0
    public var draftMessages: String = ""
    public var maxTurns: Int = 0
    public var useAgentTeam: Bool = false
    public var teamSize: Int = 3
    public var teamInstructions: String = ""
    public var templateID: UUID?
    public var templateHooksJSON: String = ""
    public var originScheduleID: UUID?
    public var skillSnapshotsJSON: String = "[]"
    public var isPinned: Bool = false
    public var isDone: Bool = false
    public var unreadAt: Date?
    public var executionRootPath: String?
    public var executionEnvironmentSnapshotJSON: String?
    public var runtimePermissionOpenRequestsJSON: String?
    public var runtimePermissionGrantsJSON: String?
    public var rememberedWorkspaceCanvasItemRawValue: String?
    public var createdAt: Date = Date()
    public var updatedAt: Date = Date()
    public var completedAt: Date?

    @Relationship(deleteRule: .cascade, inverse: \TaskRun.task)
    public var runs: [TaskRun] = []

    @Relationship(deleteRule: .cascade, inverse: \TaskEvent.task)
    public var events: [TaskEvent] = []

    @Relationship(deleteRule: .cascade, inverse: \Artifact.task)
    public var artifacts: [Artifact] = []

    @Relationship
    public var skills: [Skill] = []

    public init() {}
  }

  @Model
  public final class TaskRun {
    public var id: UUID = UUID()
    public var task: AgentTask?
    public var status: RunStatus = RunStatus.running
    public var startedAt: Date = Date()
    public var completedAt: Date?
    public var tokensUsed: Int = 0
    public var inputTokens: Int = 0
    public var outputTokens: Int = 0
    public var runtimeID: String?
    public var providerSessionId: String?
    public var providerVersion: String?
    public var executionEnvironmentSnapshotJSON: String?
    public var providerLaunchSignatureJSON: String?
    public var exitCode: Int?
    public var output: String = ""
    public var hasProtocolEvents: Bool?
    public var costUSD: Double = 0
    public var fileChangesJSON: String = "[]"
    public var stopReason: String = ""

    public init() {}
  }

  @Model
  public final class TaskEvent {
    public var id: UUID = UUID()
    public var task: AgentTask?
    public var run: TaskRun?
    public var type: String = ""
    public var payload: String = ""
    public var timestamp: Date = Date()
    public var agentName: String?
    public var agentId: String?
    public var teamName: String?
    public var category: String = "lifecycle"

    public init() {}
  }

  @Model
  public final class Artifact {
    public var id: UUID = UUID()
    public var task: AgentTask?
    public var type: String = ""
    public var path: String = ""
    public var content: String?
    public var version: Int = 1
    public var createdAt: Date = Date()

    public init() {}
  }

  @Model
  public final class Skill {
    public var id: UUID = UUID()
    public var credentialNamespaceID: UUID?
    public var name: String = ""
    public var skillDescription: String = ""
    public var icon: String = "puzzlepiece.extension"
    public var allowedTools: [String] = []
    public var disallowedTools: [String] = []
    public var customTools: [String] = []
    public var behaviorInstructions: String = ""
    public var environmentKeys: [String] = []
    public var environmentValues: [String] = []
    public var originPackageID: String?
    public var originPackageVersion: String?
    public var originComponentID: String?
    public var originComponentKind: String?
    public var originSourceKind: String?
    public var createdAt: Date = Date()
    public var updatedAt: Date = Date()
    public var isGlobal: Bool = false
    public var isBuiltIn: Bool = false
    public var workspace: Workspace?

    @Relationship(inverse: \AgentTask.skills)
    public var tasks: [AgentTask] = []

    @Relationship(inverse: \Connector.skill)
    public var connectors: [Connector] = []

    @Relationship(inverse: \LocalTool.skill)
    public var localTools: [LocalTool] = []

    public init() {}
  }

  @Model
  public final class Connector {
    public var id: UUID = UUID()
    public var credentialNamespaceID: UUID?
    public var name: String = ""
    public var serviceType: String = "custom"
    public var icon: String = "bolt.horizontal.circle"
    public var connectorDescription: String = ""
    public var baseURL: String = ""
    public var authMethod: String = "none"
    public var credentialKeys: [String] = []
    public var credentialValues: [String] = []
    public var configKeys: [String] = []
    public var configValues: [String] = []
    public var isGlobal: Bool = false
    public var testHTTPMethod: String = "GET"
    public var notes: String = ""
    public var originPackageID: String?
    public var originPackageVersion: String?
    public var originComponentID: String?
    public var originComponentKind: String?
    public var originSourceKind: String?
    public var accountAlias: String?
    public var createdAt: Date = Date()
    public var updatedAt: Date = Date()
    public var skill: Skill?
    public var workspace: Workspace?

    @Relationship(deleteRule: .cascade, inverse: \AccountBinding.account)
    public var accountBindings: [AccountBinding] = []

    public init() {}
  }

  @Model
  public final class LocalTool {
    public var id: UUID = UUID()
    public var name: String = ""
    public var toolDescription: String = ""
    public var icon: String = "terminal"
    public var toolType: String = "cli"
    public var command: String = ""
    public var arguments: String = ""
    public var isGlobal: Bool = false
    public var originPackageID: String?
    public var originPackageVersion: String?
    public var originComponentID: String?
    public var originComponentKind: String?
    public var originSourceKind: String?
    public var createdAt: Date = Date()
    public var updatedAt: Date = Date()
    public var skill: Skill?
    public var workspace: Workspace?

    public init() {}
  }

  @Model
  public final class TaskTemplate {
    public var id: UUID = UUID()
    public var name: String = ""
    public var icon: String = "rectangle.3.group"
    public var templateDescription: String = ""
    public var workspace: Workspace?
    public var beforeGoal: String = ""
    public var mainGoal: String = ""
    public var afterGoal: String = ""
    public var beforeBudget: Int = 25000
    public var mainBudget: Int = 50000
    public var afterBudget: Int = 25000
    public var beforeModel: String = "claude-haiku-4-5-20251001"
    public var mainModel: String = "claude-sonnet-4-6"
    public var afterModel: String = "claude-haiku-4-5-20251001"
    public var variablesJSON: String = "[]"
    public var hooksJSON: String = "{}"
    public var passContextToMain: Bool = true
    public var passContextToAfter: Bool = true
    public var defaultSkillIDs: [String] = []
    public var originPackageID: String?
    public var originPackageVersion: String?
    public var originComponentID: String?
    public var originComponentKind: String?
    public var originSourceKind: String?
    public var createdAt: Date = Date()
    public var updatedAt: Date = Date()

    public init() {}
  }

  @Model
  public final class TaskSchedule {
    public var id: UUID = UUID()
    public var name: String = ""
    public var isEnabled: Bool = true
    public var goal: String = ""
    public var templateID: UUID?
    public var templateVariablesJSON: String = "{}"
    public var runtimeID: String?
    public var model: String = "claude-sonnet-4-6"
    public var reasoningEffort: String?
    public var tokenBudget: Int = 50000
    public var skillIDs: [String] = []
    public var scheduleType: ScheduleType = ScheduleType.once
    public var nextFireDate: Date = Date()
    public var intervalSeconds: Int = 3600
    public var dailyHour: Int = 9
    public var dailyMinute: Int = 0
    public var weeklyDayOfWeek: Int = 2
    public var conversationContext: String = ""
    public var resultMode: ScheduleResultMode = ScheduleResultMode.sameThread
    public var sourceTaskID: UUID?
    public var runResultsJSON: String = "[]"
    public var lastFiredAt: Date?
    public var fireCount: Int = 0
    public var workspace: Workspace?
    public var createdAt: Date = Date()
    public var updatedAt: Date = Date()

    public init() {}
  }

  @Model
  public final class PluginActivation {
    public var id: UUID = UUID()
    public var pluginID: String = ""
    public var isEnabled: Bool = false
    public var recordedVersion: String = ""
    public var recordedDigest: String = ""
    public var configKeys: [String] = []
    public var configValues: [String] = []
    public var secretSettingKeys: [String] = []
    public var overriddenComponentIDs: [String] = []
    public var overridingRowIDs: [String] = []
    public var knownComponentIDs: [String] = []
    public var namespaceSeed: String = ""
    public var credentialNamespaceSeed: String = ""
    public var templateDigests: [String] = []
    public var awaitingUpdate: Bool = false
    public var revision: Int = 0
    public var createdAt: Date = Date()
    public var updatedAt: Date = Date()
    public var workspace: Workspace?

    @Relationship(deleteRule: .cascade, inverse: \AccountBinding.activation)
    public var bindings: [AccountBinding] = []

    public init() {}
  }

  @Model
  public final class AccountBinding {
    public var id: UUID = UUID()
    public var componentID: String = ""
    public var isDefault: Bool = false
    public var createdAt: Date = Date()
    public var alias: String = ""
    public var activation: PluginActivation?
    public var account: Connector?

    public init() {}
  }
}
