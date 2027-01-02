import Foundation
import SwiftData
import ASTRACore

@Model
public final class Workspace: Identifiable {
    public var id: UUID
    public var name: String
    public var primaryPath: String
    public var additionalPaths: [String]
    public var icon: String
    public var instructions: String
    public var lastUsedSkillNames: [String] = []
    public var enabledGlobalSkillIDs: [String] = []
    public var enabledGlobalConnectorIDs: [String] = []
    public var enabledGlobalToolIDs: [String] = []
    /// V19 enablement, moved by `PluginActivationMigration` onto
    /// `pluginActivations` and then cleared. Until then (a failed migration
    /// rolls it back) `WorkspaceCapabilityActivation.enabledPluginIDs(of:)`
    /// still counts it.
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
    /// Original V20 choices, read when legacy accounts become plugin bindings.
    public var defaultAccountServiceTypes: [String] = []
    public var defaultAccountConnectorIDs: [String] = []
    public var isStarred: Bool = false
    /// The code location new chats default to. `nil` means the primary path; a
    /// non-nil value is the absolute path of the active configured repository or
    /// a git worktree. Existing threads are never moved by this value: they keep
    /// their own `executionRootPath` snapshot.
    public var activeWorkingPath: String?
    /// JSON-encoded default execution environment for new runs. Nil means host.
    /// Existing threads keep their own task/run snapshot once execution starts.
    public var activeExecutionEnvironmentJSON: String?
    /// What Remove kept of this workspace's plugin activations, as JSON
    /// (`RetiredPluginActivation`). Owned by `WorkspaceCapabilityActivation`.
    public var retiredPluginActivationsJSON: String?
    /// When the workspace left the list. Nil: it is in use. Nothing starts in an
    /// archived workspace, and everything in it can be read. Written only by
    /// `TaskLifecycleCoordinator.archiveWorkspace`.
    public var archivedAt: Date?
    /// The one or two letters a person chose. Nil: they come from the name.
    public var tileLetters: String?
    /// The color a person chose, by name. Nil, or a name this version does not
    /// know: it comes from the id.
    public var tileColorName: String?
    public var createdAt: Date
    public var updatedAt: Date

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

    /// Installed plugins and their per-workspace state, owned by
    /// `WorkspaceCapabilityActivation`.
    @Relationship(deleteRule: .cascade, inverse: \PluginActivation.workspace)
    public var pluginActivations: [PluginActivation] = []

    /// On a never-inserted launch copy only: the plugin definitions its
    /// request froze at submission, which its plugins are projected from
    /// instead of the live library. Nil everywhere else. Set only by
    /// `TaskExecutionLaunchSnapshotApplicator`; never stored.
    @Transient
    public var launchPluginDefinitions: [PluginPackage]? = nil

    /// Transport of request-owned acceptance evidence in never-inserted launch
    /// graphs, including the absence of a baseline in legacy requests.
    @Transient
    public var launchStandaloneToolRoles: TaskStandaloneToolRoles.LaunchEvidence? = nil

    /// On a never-inserted launch copy only: the skills its request accepted as
    /// selected on their own (`SkillLaunchRecord.captureAuthored`). The lists
    /// that said so may have changed while it waited.
    @Transient
    public var launchAuthoredSkillIDs: Set<UUID> = []

    public init(
        name: String,
        primaryPath: String,
        additionalPaths: [String] = [],
        icon: String = "folder.fill",
        instructions: String = ""
    ) {
        self.id = UUID()
        self.name = Self.displayName(name: name, primaryPath: primaryPath)
        self.primaryPath = primaryPath
        self.additionalPaths = additionalPaths
        self.icon = icon
        self.instructions = instructions
        self.lastUsedSkillNames = []
        self.enabledPackIDs = []
        self.shelfVisibilityOverrideIDs = []
        self.shelfVisibilityOverrideValues = []
        self.isStarred = false
        self.activeWorkingPath = nil
        self.activeExecutionEnvironmentJSON = nil
        self.createdAt = Date()
        self.updatedAt = Date()
    }

    public var shelfVisibilityOverrides: [String: Bool] {
        get {
            var overrides: [String: Bool] = [:]
            for (index, shelfID) in shelfVisibilityOverrideIDs.enumerated() {
                let normalizedShelfID = shelfID.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !normalizedShelfID.isEmpty, index < shelfVisibilityOverrideValues.count else { continue }
                overrides[normalizedShelfID] = shelfVisibilityOverrideValues[index]
            }
            return overrides
        }
        set {
            let normalizedOverrides = Self.normalizedShelfVisibilityOverrides(newValue)
            let orderedShelfIDs = normalizedOverrides.keys.sorted()
            shelfVisibilityOverrideIDs = orderedShelfIDs
            shelfVisibilityOverrideValues = orderedShelfIDs.map { normalizedOverrides[$0] ?? false }
        }
    }

    private static func normalizedShelfVisibilityOverrides(_ overrides: [String: Bool]) -> [String: Bool] {
        var normalized: [String: Bool] = [:]
        for rawShelfID in overrides.keys.sorted() {
            let shelfID = rawShelfID.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !shelfID.isEmpty else { continue }
            normalized[shelfID] = overrides[rawShelfID] ?? false
        }
        return normalized
    }

    /// The directory new chats and the Repository panel currently operate in:
    /// the active repository/worktree when one is selected, otherwise primary.
    public var resolvedWorkingPath: String {
        if let active = activeWorkingPath,
           !active.isEmpty,
           FileManager.default.fileExists(atPath: active) {
            return active
        }
        return primaryPath
    }

    /// True when the workspace is focused on a non-primary code location.
    public var isUsingWorktree: Bool {
        guard let active = activeWorkingPath, !active.isEmpty else { return false }
        return active != primaryPath
    }

    /// Enabled plugin IDs, derived from `pluginActivations` (and, until the
    /// V20 migration has moved it, the legacy enablement:
    /// `WorkspaceCapabilityActivation.enabledPluginIDs(of:)`).
    public var enabledCapabilityIDs: [String] {
        WorkspaceCapabilityActivation.enabledPluginIDs(of: self)
    }

    /// Every plugin with an activation here, on or off, and its recorded
    /// version, paired by index.
    public var installedPluginIDs: [String] {
        WorkspaceCapabilityActivation.state(of: self).pluginIDs
    }

    public var installedPluginVersions: [String] {
        WorkspaceCapabilityActivation.state(of: self).pluginVersions
    }

    public func installedVersion(of pluginID: String) -> String? {
        WorkspaceCapabilityActivation.activation(for: pluginID, in: self)?.recordedVersion
    }

    public var installedPluginIDSet: Set<String> {
        Set(installedPluginIDs)
    }

    public var isArchived: Bool { archivedAt != nil }

    public var displayPath: String {
        URL(fileURLWithPath: primaryPath).lastPathComponent
    }

    public static func displayName(name: String, primaryPath: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        let placeholderNames: Set<String> = ["", "untitled", "untitled workspace", "new workspace", "asdf", "asdfadsf"]
        if !placeholderNames.contains(lower) {
            return trimmed
        }

        let folderName = URL(fileURLWithPath: primaryPath).lastPathComponent
            .replacingOccurrences(of: "-", with: " ")
            .replacingOccurrences(of: "_", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return folderName.isEmpty ? "Workspace" : folderName.capitalized
    }

    /// Tells views that one of the lists above changed. Before macOS 26
    /// SwiftData tells them when the list itself is written, but not when a
    /// child is linked from its own side or deleted. Changes no data.
    public func noteListChanged<Child>(_ list: KeyPath<Workspace, [Child]>) {
        withMutation(keyPath: list) {}
    }

    public var totalCost: Double {
        tasks.reduce(0) { $0 + $1.costUSD }
    }

    public var totalTokens: Int {
        tasks.reduce(0) { $0 + $1.tokensUsed }
    }
}
