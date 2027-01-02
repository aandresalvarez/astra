import Foundation
import SwiftData
import ASTRACore
import ASTRAModels
import ASTRAPersistence

enum TaskCapabilityResolutionScope: Equatable {
    case fullInventory
    case providerLaunch(contextText: String)

    var auditName: String {
        switch self {
        case .fullInventory:
            return "full_inventory"
        case .providerLaunch:
            return "provider_launch"
        }
    }

    var contextText: String {
        switch self {
        case .fullInventory:
            return ""
        case .providerLaunch(let contextText):
            return contextText
        }
    }

    var isProviderLaunch: Bool {
        if case .providerLaunch = self { return true }
        return false
    }
}

struct TaskCapabilityResolutionSnapshot {
    let fullInventory: TaskCapabilityPromptScope
    let providerLaunch: TaskCapabilityPromptScope
    let providerLaunchContextText: String
    let connectorCredentialExposurePolicy: ConnectorRuntimeProjection.CredentialExposurePolicy
    /// The messages the context text was taken from (`TaskTurnIntentSnapshot.textEventIDs`).
    let contextTextEventIDs: [UUID]

    static func capture(
        for task: AgentTask,
        providerLaunchContextText: String,
        additionalCredentialGrants: [PermissionGrant] = [],
        turnIntentSnapshot: TaskTurnIntentSnapshot? = nil,
        runtime: AgentRuntimeID? = nil,
        secretStore: SecretStore = KeychainSecretStore(),
        // Kept temporarily as a source-compatible migration seam. Automatic
        // permission mode no longer broadens credential delivery.
        exposeAllConnectorCredentials _: Bool = false
    ) -> TaskCapabilityResolutionSnapshot {
        let activationText = turnIntentSnapshot?.activationText
            ?? providerLaunchContextText.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolver = TaskCapabilityResolver(
            task: task,
            additionalCredentialGrants: additionalCredentialGrants,
            runtime: runtime,
            secretStore: secretStore
        )
        return TaskCapabilityResolutionSnapshot(
            fullInventory: resolver.resolvedScope(.fullInventory),
            providerLaunch: resolver.activationScope(contextText: activationText),
            providerLaunchContextText: activationText,
            connectorCredentialExposurePolicy: resolver.connectorCredentialExposurePolicy,
            contextTextEventIDs: turnIntentSnapshot?.textEventIDs ?? []
        )
    }

    /// The same snapshot, also exposing `labels`.
    ///
    /// A grant can land between capture and launch: in Auto the launch gate
    /// allows a connector for the task without asking. A launch built from the
    /// captured exposure would then start without the credential the chat says
    /// was allowed. Scope stays what admission resolved; the exposure, and the
    /// connector environment the process is built from, are refreshed from
    /// the durable task grants the caller reads.
    func addingApprovedCredentialLabels(
        _ labels: [String],
        secretStore: SecretStore = KeychainSecretStore()
    ) -> TaskCapabilityResolutionSnapshot {
        // Re-projected even when no label is new: a secret rotated or deleted
        // between admission and launch must not reach the process as it was.
        var policy = connectorCredentialExposurePolicy
        policy.approvedCredentialLabels.formUnion(labels)
        return TaskCapabilityResolutionSnapshot(
            fullInventory: fullInventory.reprojectingConnectorEnvironment(policy: policy, secretStore: secretStore),
            providerLaunch: providerLaunch.reprojectingConnectorEnvironment(policy: policy, secretStore: secretStore),
            providerLaunchContextText: providerLaunchContextText,
            connectorCredentialExposurePolicy: policy,
            contextTextEventIDs: contextTextEventIDs
        )
    }

    func scope(_ requestedScope: TaskCapabilityResolutionScope) -> TaskCapabilityPromptScope {
        switch requestedScope {
        case .fullInventory:
            return fullInventory
        case .providerLaunch:
            return providerLaunch
        }
    }
}

struct TaskCapabilityResolver {
    struct ResourceInventory {
        let behaviorSkills: [Skill]
        let connectors: [Connector]
        let localTools: [LocalTool]
    }

    private let task: AgentTask
    private let additionalCredentialGrants: [PermissionGrant]
    private let runtime: AgentRuntimeID?
    private let secretStore: SecretStore
    /// Derived values live for one resolution. In particular every inventory
    /// read shares the same projected skills and their attached account copies.
    private let memo = Memo()

    /// What a launch leaves out because its package waits for approval. The
    /// package list alone is not enough: a task can carry the package's skill
    /// pinned as a row, with its tools, or saved as a snapshot. A snapshot
    /// records no origin, and the package may have renamed or dropped the skill
    /// since, so it is used only when it copies a skill that is still there and
    /// that no withheld package owns.
    private struct WithheldCapabilities {
        var packageIDs = Set<String>()
        /// Their skills, for rows that record no plugin
        /// (`CapabilityRuntimeResourceMatcher.copyKey`).
        var skillCopyKeys = Set<String>()
        var toolCopyKeys = Set<String>()
        var usableSkillIDs = Set<String>()
        var usableSkillNames = Set<String>()
        /// The usable ones whose row records its plugin.
        var usableOriginSkillIDs = Set<String>()
        var usableToolIDs = Set<String>()
        /// The usable ones an approved plugin has, by origin or as a component.
        var approvedToolIDs = Set<String>()
        var usableConnectorIDs = Set<String>()
        /// Accounts a plugin that may run binds, whoever created them.
        var boundAccountIDs = Set<UUID>()
        /// The same for the tools of its own components.
        var componentToolIDs = Set<UUID>()
        /// Shared tools and accounts the workspace lists on their own.
        var listedIDs = Set<String>()

        /// An attachment of a withheld skill goes with it, unless the workspace
        /// or a plugin that may run has it on its own.
        func withholds(_ tool: LocalTool) -> Bool {
            guard !packageIDs.isEmpty else { return false }
            if owns(tool.originPackageID) { return true }
            if componentToolIDs.contains(tool.id) { return false }
            if CapabilityRuntimeResourceMatcher.copyKey(of: tool).map(toolCopyKeys.contains) ?? false { return true }
            return !listedIDs.contains(tool.id.uuidString) && tool.skill.map(owns) ?? false
        }

        /// An account with no recorded plugin is the person's, whatever
        /// connector it resembles.
        func withholds(_ account: Connector) -> Bool {
            guard !packageIDs.isEmpty, !boundAccountIDs.contains(account.id) else { return false }
            return owns(account.originPackageID)
                || !listedIDs.contains(account.id.uuidString) && account.skill.map(owns) ?? false
        }

        func owns(_ originPackageID: String?) -> Bool {
            originPackageID.map(packageIDs.contains) ?? false
        }

        func owns(_ skill: Skill) -> Bool {
            guard !packageIDs.isEmpty else { return false }
            return owns(skill.originPackageID)
                || CapabilityRuntimeResourceMatcher.copyKey(of: skill).map(skillCopyKeys.contains) ?? false
        }

        func owns(_ snapshot: SkillSnapshotConfig) -> Bool {
            guard !packageIDs.isEmpty else { return false }
            // Its row may have been edited since, and no longer be a copy.
            if skillCopyKeys.contains(CapabilityRuntimeResourceMatcher.copyKey(
                name: snapshot.name, instructions: snapshot.behaviorInstructions
            )), !(snapshot.id.map(usableOriginSkillIDs.contains) ?? false) { return true }
            guard let id = snapshot.id else {
                return !usableSkillNames.contains(CapabilityRuntimeResourceMatcher.normalizedName(snapshot.name))
            }
            return !usableSkillIDs.contains(id)
        }

        /// A skill that stays can have a withheld package's tool or account
        /// attached, and its snapshot would grant the tool's command. The tool's
        /// row may have been edited since, so what was saved is checked too.
        func trimmed(_ snapshot: SkillSnapshotConfig) -> SkillSnapshotConfig {
            guard !packageIDs.isEmpty else { return snapshot }
            var copy = snapshot
            copy.localToolIDs = copy.localToolIDs?.filter(usableToolIDs.contains)
            copy.localToolSnapshots = copy.localToolSnapshots?.filter { tool in
                guard let id = tool.id, usableToolIDs.contains(id) else { return false }
                return approvedToolIDs.contains(id) || !toolCopyKeys.contains(CapabilityRuntimeResourceMatcher.copyKey(
                    name: tool.name, type: tool.toolType, command: tool.command, arguments: tool.arguments))
            }
            copy.connectorIDs = copy.connectorIDs?.filter(usableConnectorIDs.contains)
            copy.connectorSnapshots = copy.connectorSnapshots?.filter { $0.id.map(usableConnectorIDs.contains) ?? false }
            return copy
        }
    }

    private final class Memo {
        var projection: PluginRuntimeProjection?
        var pendingLegacySkills: [Skill]?
        var enabledCapabilityPackages: [PluginPackage]?
        var withheld = WithheldCapabilities()
        var globalSkills: [Skill]?
        var globalConnectors: [Connector]?
        var globalLocalTools: [LocalTool]?
    }

    init(
        task: AgentTask,
        additionalCredentialGrants: [PermissionGrant] = [],
        runtime: AgentRuntimeID? = nil,
        secretStore: SecretStore = KeychainSecretStore()
    ) {
        self.task = task
        self.additionalCredentialGrants = additionalCredentialGrants
        self.runtime = runtime
        self.secretStore = secretStore
    }

    var resourceInventory: ResourceInventory {
        let connectors = allConnectors
        return ResourceInventory(
            behaviorSkills: allBehaviorSkills(connectors: connectors),
            connectors: connectors,
            localTools: allLocalTools
        )
    }

    var resolver: SkillResolver {
        let shelfAvailabilityPolicy = WorkspaceShelfRuntimePolicy.resolvedShelfAvailabilityPolicy(for: task.workspace)
        let standaloneTools = allLocalTools.filter { $0.skill == nil }
        let standaloneSnapshots = standaloneTools.map(LocalToolSnapshotConfig.init(localTool:))
        let liveConnectors = allConnectors
        let liveSkills = allBehaviorSkills(connectors: liveConnectors)

        var liveCLICommands = Set(
            allLocalTools
                .filter { $0.toolType != "mcp" && !$0.command.isEmpty }
                .map(\.command)
        )
        if Self.shouldExposeBrowserBridge(for: task, shelfAvailabilityPolicy: shelfAvailabilityPolicy) {
            liveCLICommands.insert("astra-browser")
        }

        var liveEnvVars: [String: String] = [:]
        for skill in liveSkills {
            for (key, value) in skill.environmentVariables {
                liveEnvVars[key] = value
            }
        }

        let connEnvVars = ConnectorRuntimeProjection(
            connectors: liveConnectors,
            secretStore: secretStore,
            credentialExposurePolicy: connectorCredentialExposurePolicy,
            defaultConnectorIDs: pluginProjection.defaultAccountIDs
        )
            .environmentVariables()

        return SkillResolver(
            effectiveSnapshots: effectiveSkillSnapshots,
            detachedSnapshots: detachedSkillSnapshots,
            standaloneToolSnapshots: standaloneSnapshots,
            liveLocalToolCommands: liveCLICommands,
            liveSkillEnvVars: liveEnvVars,
            connectorEnvVars: connEnvVars
        )
    }

    var allBehaviorSkills: [Skill] {
        allBehaviorSkills(connectors: allConnectors)
    }

    private func allBehaviorSkills(connectors: [Connector]) -> [Skill] {
        // Enabled package definitions are authoritative over stale live task
        // references with the same package/component identity.
        var combined = enabledPackageSkills() + pinnedSkills()
        // An override row comes in only through the projection, never as
        // the skill of a connector a shared list turned on.
        let overriding = overridingRowIDs()
        for connector in connectors {
            guard let skill = connector.skill, !overriding.contains(skill.id), !memo.withheld.owns(skill),
                  permitsLegacyOrigin(skill.originPackageID, id: skill.id, shared: skill.isGlobal, kind: .skill) else { continue }
            combined.append(skill)
        }
        return uniqueSkills(combined)
    }

    var allConnectors: [Connector] {
        let enabledGlobalIDs = Set(task.workspace?.enabledGlobalConnectorIDs ?? [])
        let workspaceID = task.workspace?.id
        let packageSkills = enabledPackageSkills()
        let projectedIDs = Set(enabledPackageConnectors().map(\.id))
        // An account bound to one of this workspace's plugins reaches a run
        // only through its binding (the projection), so turning the plugin
        // off takes it out of scope, unless the workspace also lists it on
        // its own (`WorkspaceCapabilityActivation.bindingOnlyAccountIDs`).
        let bindingOnly = bindingOnlyAccountIDs()
        let fromSkills = (pinnedSkills() + packageSkills).flatMap(\.connectors).filter { connector in
            if projectedIDs.contains(connector.id) { return true }
            guard !bindingOnly.contains(connector.id) else { return false }
            if connector.isGlobal {
                return enabledGlobalIDs.contains(connector.id.uuidString)
            }
            return connector.workspace?.id == workspaceID && !WorkspaceCapabilities.isPluginAccount(connector)
        }
        let standalone = task.workspace?.connectors.filter {
            $0.skill == nil && !$0.isGlobal && !bindingOnly.contains($0.id)
                && !WorkspaceCapabilities.isPluginAccount($0)
        } ?? []
        // Binding copies own workspace aliases and credential scope.
        // Prefer them over the same managed account attached to a pinned skill.
        var all = enabledPackageConnectors() + fromSkills + standalone

        if let ws = task.workspace, !ws.enabledGlobalConnectorIDs.isEmpty {
            let enabledIDs = Set(ws.enabledGlobalConnectorIDs)
            all += globalConnectors().filter {
                enabledIDs.contains($0.id.uuidString) && !bindingOnly.contains($0.id)
            }
        }

        // Whatever way an account got here, one that is switched off in this
        // workspace goes no further: this list is what a run, its broker and
        // its environment are built from. An account a withheld plugin created
        // stays only when an approved plugin binds it.
        let switchedOff = task.workspace.map(ConnectionSwitch.offAccountIDs(in:)) ?? []
        var seen = Set<UUID>()
        let unique = all
            .filter { !memo.withheld.withholds($0) }
            .filter { !switchedOff.contains($0.id) && seen.insert($0.id).inserted }
            .filter(ConnectorSecurityPolicy.isRuntimeSafe)
        // Inventory ranking may use configuration/readiness, but never task
        // prose. Turn evidence is applied only after activation below.
        return ConnectorPreflightService.preferredRuntimeConnectors(
            from: unique,
            contextText: ""
        )
    }

    var allLocalTools: [LocalTool] {
        // A tool an activation names as an override reaches a run only
        // through the projection, while its plugin is on.
        let overriding = overridingRowIDs()
        let pinnedTools = pinnedSkills().flatMap(\.localTools).filter { !overriding.contains($0.id) }
        let fromSkills = pinnedTools + enabledPackageSkills().flatMap(\.localTools)
        let standalone = task.workspace?.localTools.filter {
            $0.skill == nil && !$0.isGlobal && !overriding.contains($0.id)
                && permitsLegacyOrigin($0.originPackageID, id: $0.id, shared: false, kind: .tool)
        } ?? []
        var all = fromSkills + standalone + enabledPackageLocalTools()

        if let ws = task.workspace, !ws.enabledGlobalToolIDs.isEmpty {
            let enabledIDs = Set(ws.enabledGlobalToolIDs)
            all += globalLocalTools().filter { enabledIDs.contains($0.id.uuidString) && !overriding.contains($0.id) }
        }

        var seen = Set<UUID>()
        return all.filter {
            !memo.withheld.withholds($0) && seen.insert($0.id).inserted
                && LocalToolSecurityPolicy.isSafe(command: $0.command, arguments: $0.arguments)
        }
    }

    var enabledBrowserAdapters: [String] {
        Self.enabledBrowserAdapters(
            for: task.workspace,
            packages: CapabilityRuntimeResourceMatcher.packageDefinitions(for: task.workspace),
            approvalRecords: CapabilityApprovalStore().records()
        )
    }

    var enabledMCPServerManifests: [RunPermissionManifest.MCPServer] {
        Self.enabledMCPServerManifests(
            for: task.workspace,
            packages: CapabilityRuntimeResourceMatcher.packageDefinitions(for: task.workspace),
            approvalRecords: CapabilityApprovalStore().records()
        )
    }

    private func enabledPackageSkills() -> [Skill] {
        // An approved plugin can name a withheld one's skill as an override.
        (pluginProjection.skills + pendingLegacySkills()).filter { !memo.withheld.owns($0) }
    }

    /// A deferred migration leaves V19's explicit selections authoritative.
    /// Read only selected, policy-allowed legacy rows until an activation exists;
    /// never synthesize enablement or mutate migration state during resolution.
    private func pendingLegacySkills() -> [Skill] {
        if let cached = memo.pendingLegacySkills { return cached }
        guard let workspace = task.workspace else { return [] }
        let packages = enabledCapabilityPackages().filter {
            WorkspaceCapabilityActivation.hasPendingLegacyEnablement($0.id, in: workspace)
        }
        guard !packages.isEmpty else {
            memo.pendingLegacySkills = []
            return []
        }
        let shared = Set(WorkspaceCapabilityActivation.state(of: workspace).globalSkillIDs)
        let candidates = (workspaceSkills() + globalSkills() + task.skills).filter {
            !$0.isDeleted && ($0.isGlobal ? shared.contains($0.id.uuidString)
                : $0.workspace?.id == workspace.id)
        }
        let skills = packages.flatMap { package in
            package.skills.compactMap { spec in
                guard let row = CapabilityRuntimeResourceMatcher.preferredPackageSkill(spec, package: package, candidates: candidates)
                else { return nil as Skill? }
                let copy = TaskExecutionLaunchSnapshotApplicator.detachedSkill(row)
                for tool in SkillAttachmentVisibility.tools(of: row, in: workspace) {
                    _ = TaskExecutionLaunchSnapshotApplicator.detachedLocalTool(tool, skill: copy)
                }
                for account in SkillAttachmentVisibility.connectors(of: row, in: workspace) {
                    _ = TaskExecutionLaunchSnapshotApplicator.detachedConnector(account, skill: copy)
                }
                return copy
            }
        }
        memo.pendingLegacySkills = skills
        UnmanagedResolutionGraphs.adopt(skills, by: task)
        return skills
    }

    private func enabledPackageConnectors() -> [Connector] {
        pluginProjection.connectors + pendingLegacySkills().flatMap(\.connectors)
    }

    private func enabledPackageLocalTools() -> [LocalTool] {
        pluginProjection.tools
    }

    /// The enabled plugins' skills and tools, built from the workspace's
    /// activations, plus copies of their bound accounts wired to each
    /// plugin's first skill.
    private var pluginProjection: PluginRuntimeProjection {
        if let cached = memo.projection { return cached }
        let projection = PluginRuntimeProjection.project(
            workspace: task.workspace,
            packages: enabledCapabilityPackages(),
            connectorMode: .runtimeCopies
        )
        memo.projection = projection
        // For a never-inserted task (a launch copy, a composer preview) its
        // owner releases these with the task (`UnmanagedGraphRelease`).
        UnmanagedResolutionGraphs.adopt(
            (projection.skills as [any PersistentModel]) + (projection.tools as [any PersistentModel])
                + (projection.connectors as [any PersistentModel]), by: task)
        return projection
    }

    /// The task's pinned skills, less the rows the workspace's activations
    /// name as overrides: such a row reaches a run only through the
    /// projection, while its plugin is on, even when a task pinned it (or
    /// kept a pin from before the migration).
    private func pinnedSkills() -> [Skill] {
        let overriding = overridingRowIDs()
        return task.skills.filter {
            !overriding.contains($0.id) && !memo.withheld.owns($0)
                && permitsLegacyOrigin($0.originPackageID, id: $0.id, shared: $0.isGlobal, kind: .skill)
        }
    }

    private func permitsLegacyOrigin(_ pluginID: String?, id: UUID, shared: Bool,
                                     kind: WorkspaceCapabilityActivation.SharedResourceKind) -> Bool {
        guard let workspace = task.workspace else { return true }
        guard !memo.withheld.owns(pluginID) else { return false }
        return WorkspaceCapabilityActivation.permitsPendingLegacyResource(pluginID, id: id, shared: shared, kind: kind, in: workspace)
    }

    private func overridingRowIDs() -> Set<UUID> {
        task.workspace.map(WorkspaceCapabilityActivation.overridingRowIDs(of:)) ?? []
    }

    private func bindingOnlyAccountIDs() -> Set<UUID> {
        task.workspace.map(WorkspaceCapabilityActivation.bindingOnlyAccountIDs(of:)) ?? []
    }

    private func enabledCapabilityPackages() -> [PluginPackage] {
        if let cached = memo.enabledCapabilityPackages { return cached }
        let packages = CapabilityRuntimeResourceMatcher.enabledPackages(for: task.workspace)
        memo.enabledCapabilityPackages = packages
        return packages
    }

    private func workspaceSkills() -> [Skill] {
        task.workspace?.skills.filter { !$0.isGlobal } ?? []
    }

    private func workspaceConnectors() -> [Connector] {
        task.workspace?.connectors.filter { !$0.isGlobal } ?? []
    }

    private func workspaceLocalTools() -> [LocalTool] {
        task.workspace?.localTools.filter { !$0.isGlobal } ?? []
    }

    /// A composer projection is never inserted (see `ComposerTaskProjection`),
    /// but its workspace is, and that store holds the same global catalog the
    /// submitted task will resolve against.
    private var globalCatalogContext: ModelContext? {
        task.modelContext ?? task.workspace?.modelContext
    }

    private func globalSkills() -> [Skill] {
        if let cached = memo.globalSkills { return cached }
        let resolved = fetchGlobalSkills()
        memo.globalSkills = resolved
        return resolved
    }

    private func fetchGlobalSkills() -> [Skill] {
        guard let ctx = globalCatalogContext else {
            return task.workspace?.skills.filter { $0.isGlobal } ?? []
        }
        let descriptor = FetchDescriptor<Skill>(predicate: #Predicate { $0.isGlobal == true })
        do {
            return try ctx.fetch(descriptor)
        } catch {
            AppLogger.error(
                "Failed to load global skills for capability resolution: \(error.localizedDescription)",
                category: "Capabilities",
                taskID: task.id
            )
            return task.workspace?.skills.filter { $0.isGlobal } ?? []
        }
    }

    private func globalConnectors() -> [Connector] {
        if let cached = memo.globalConnectors { return cached }
        let resolved = fetchGlobalConnectors()
        memo.globalConnectors = resolved
        return resolved
    }

    private func fetchGlobalConnectors() -> [Connector] {
        guard let ctx = globalCatalogContext else {
            return task.workspace?.connectors.filter { $0.isGlobal } ?? []
        }
        let descriptor = FetchDescriptor<Connector>(predicate: #Predicate { $0.isGlobal == true })
        do {
            return try ctx.fetch(descriptor)
        } catch {
            AppLogger.error(
                "Failed to load global connectors for capability resolution: \(error.localizedDescription)",
                category: "Capabilities",
                taskID: task.id
            )
            return task.workspace?.connectors.filter { $0.isGlobal } ?? []
        }
    }

    private func globalLocalTools() -> [LocalTool] {
        if let cached = memo.globalLocalTools { return cached }
        let resolved = fetchGlobalLocalTools()
        memo.globalLocalTools = resolved
        return resolved
    }

    private func fetchGlobalLocalTools() -> [LocalTool] {
        guard let ctx = globalCatalogContext else {
            return task.workspace?.localTools.filter { $0.isGlobal } ?? []
        }
        let descriptor = FetchDescriptor<LocalTool>(predicate: #Predicate { $0.isGlobal == true })
        do {
            return try ctx.fetch(descriptor)
        } catch {
            AppLogger.error(
                "Failed to load global local tools for capability resolution: \(error.localizedDescription)",
                category: "Capabilities",
                taskID: task.id
            )
            return task.workspace?.localTools.filter { $0.isGlobal } ?? []
        }
    }

    private func uniqueSkills(_ skills: [Skill]) -> [Skill] {
        var order: [String] = []
        var selected: [String: Skill] = [:]
        for skill in skills {
            let key = logicalSkillKey(skill)
            guard let existing = selected[key] else {
                selected[key] = skill
                order.append(key)
                continue
            }
            if prefersNewerOwnedSkill(skill, over: existing) {
                selected[key] = skill
            }
        }
        return order.compactMap { selected[$0] }
    }

    private func logicalSkillKey(_ skill: Skill) -> String {
        let packageID = skill.originPackageID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let componentID = skill.originComponentID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !packageID.isEmpty, !componentID.isEmpty else {
            return "skill:\(skill.id.uuidString)"
        }
        return "package:\(packageID):\(componentID)"
    }

    private func prefersNewerOwnedSkill(_ candidate: Skill, over existing: Skill) -> Bool {
        if let candidateVersion = candidate.originPackageVersion.flatMap(SemanticVersion.init(string:)),
           let existingVersion = existing.originPackageVersion.flatMap(SemanticVersion.init(string:)),
           candidateVersion != existingVersion {
            return candidateVersion > existingVersion
        }
        if candidate.updatedAt != existing.updatedAt {
            return candidate.updatedAt > existing.updatedAt
        }
        return candidate.id.uuidString < existing.id.uuidString
    }

    private func uniqueConnectors(_ connectors: [Connector]) -> [Connector] {
        var seen = Set<UUID>()
        return connectors.filter { seen.insert($0.id).inserted }
    }

    private func uniqueTools(_ tools: [LocalTool]) -> [LocalTool] {
        var seen = Set<UUID>()
        return tools.filter { seen.insert($0.id).inserted }
    }

    static func enabledBrowserAdapters(
        for workspace: Workspace?,
        packages: [PluginPackage],
        approvalRecords: [CapabilityApprovalRecord] = []
    ) -> [String] {
        guard let workspace else { return [] }
        let enabledPackageIDs = Set(workspace.enabledCapabilityIDs)
        guard !enabledPackageIDs.isEmpty else { return [] }
        let context = CapabilityCatalogPolicyContext.workspaceUser(
            workspace: workspace,
            approvalRecords: approvalRecords
        )

        var seen = Set<String>()
        var adapters: [String] = []
        for package in PluginRuntimeProjection.runnable(packages, in: workspace)
            where enabledPackageIDs.contains(package.id)
                && CapabilityCatalogPolicy.decision(for: package, context: context).canRun {
            for adapter in package.browserAdapters {
                guard let normalized = BrowserSiteAdapterID.normalized(adapter),
                      seen.insert(normalized).inserted else { continue }
                adapters.append(normalized)
            }
        }
        return adapters
    }

    static func enabledMCPServerManifests(
        for workspace: Workspace?,
        packages: [PluginPackage],
        approvalRecords: [CapabilityApprovalRecord] = []
    ) -> [RunPermissionManifest.MCPServer] {
        guard let workspace else { return [] }
        let enabledPackageIDs = Set(workspace.enabledCapabilityIDs)
        guard !enabledPackageIDs.isEmpty else { return [] }
        // Single-user admin model: the manifest reflects what actually runs,
        // so it uses the same currentUser context as MCPRuntimeProjection.
        let context = CapabilityCatalogPolicyContext.currentUser(
            workspace: workspace,
            approvalRecords: approvalRecords
        )

        return PluginRuntimeProjection.runnable(packages, in: workspace)
            .filter { enabledPackageIDs.contains($0.id) }
            .filter { CapabilityCatalogPolicy.decision(for: $0, context: context).canRun }
            .flatMap { package in
                package.mcpServers.map { server in
                    RunPermissionManifest.MCPServer(
                        id: server.id,
                        packageID: package.id,
                        displayName: server.displayName,
                        transport: server.transport.rawValue,
                        allowedTools: server.allowedTools,
                        excludedTools: server.excludedTools,
                        resourcesEnabled: server.resourcesEnabled,
                        promptsEnabled: server.promptsEnabled,
                        trustLevel: server.trustLevel.rawValue
                    )
                }
            }
            .sorted {
                if $0.packageID != $1.packageID { return $0.packageID < $1.packageID }
                return $0.id < $1.id
            }
    }

    func promptScope(contextText: String = "") -> TaskCapabilityPromptScope {
        launchResolver().makePromptScope(contextText: contextText, forcePrune: false)
    }

    func activationScope(contextText: String = "") -> TaskCapabilityPromptScope {
        launchResolver().makePromptScope(contextText: contextText, forcePrune: true)
    }

    /// Every skill a launch may use, before the turn narrows them. Less those
    /// of a plugin that is on but may not run, with the rows that replace
    /// them: the run stops if it needs one.
    var launchSkills: [Skill] {
        let launch = launchResolver()
        let packages = launch.enabledCapabilityPackages()
        let runnable = CapabilityRuntimeResourceMatcher.runnablePackageIDs(packages, in: task.workspace)
        let resolver = TaskCapabilityResolver(task: task, additionalCredentialGrants: additionalCredentialGrants,
                                              runtime: runtime, secretStore: secretStore)
        resolver.memo.withheld = launch.memo.withheld
        resolver.memo.enabledCapabilityPackages = packages.filter { runnable.contains($0.id) }
        // Read before the pack policy, which may already have dropped one.
        let blocked = CapabilityRuntimeResourceMatcher.enabledPackageIDs(in: task.workspace).subtracting(runnable)
        return resolver.allBehaviorSkills.filter { !CapabilityRuntimeResourceMatcher.isOrigin($0.originPackageID, in: blocked) }
    }

    /// Resolves what a launch hands to the agent: the inventory less the
    /// packages waiting for approval. The inventory itself keeps them, because
    /// it also freezes a queued request's accounts and finds secrets to redact.
    private func launchResolver() -> TaskCapabilityResolver {
        let packages = CapabilityRuntimeResourceMatcher.withheldPackages(for: task.workspace)
        guard !packages.isEmpty else { return self }
        let packageIDs = Set(packages.map(\.id))
        let resolver = TaskCapabilityResolver(task: task, additionalCredentialGrants: additionalCredentialGrants,
                                              runtime: runtime, secretStore: secretStore)
        resolver.memo.enabledCapabilityPackages = enabledCapabilityPackages().filter { !packageIDs.contains($0.id) }
        let runnable = CapabilityRuntimeResourceMatcher.runnablePackageIDs(resolver.enabledCapabilityPackages(), in: task.workspace)
        // A skill or tool an approved plugin has too is approved.
        let approved = resolver.enabledCapabilityPackages().filter { runnable.contains($0.id) }
        var withheld = WithheldCapabilities(packageIDs: packageIDs,
            skillCopyKeys: CapabilityRuntimeResourceMatcher.copyKeys(of: packages)
                .subtracting(CapabilityRuntimeResourceMatcher.copyKeys(of: approved)),
            toolCopyKeys: CapabilityRuntimeResourceMatcher.toolCopyKeys(of: packages)
                .subtracting(CapabilityRuntimeResourceMatcher.toolCopyKeys(of: approved)))
        // An override row names no origin. It is a plugin's, and usable only
        // while the launch itself projects it.
        let overriding = overridingRowIDs()
        let rows = (task.skills + workspaceSkills() + globalSkills()).filter {
            !$0.isDeleted && !overriding.contains($0.id) && !withheld.owns($0)
        }
        let projected = resolver.enabledPackageSkills().filter { !withheld.owns($0) }
        let usable = rows + projected
        let tools = (rows.flatMap(\.localTools) + workspaceLocalTools() + globalLocalTools()).filter { !overriding.contains($0.id) }
            + projected.flatMap(\.localTools) + resolver.enabledPackageLocalTools()
        let connectors = usable.flatMap(\.connectors) + workspaceConnectors() + globalConnectors()
        func ofRunnable(_ ids: [String: Set<UUID>]) -> Set<UUID> {
            ids.filter { runnable.contains($0.key) }.values.reduce(into: Set<UUID>()) { $0.formUnion($1) }
        }
        // An approved plugin may still bind an account a withheld one created.
        withheld.boundAccountIDs = ofRunnable(resolver.pluginProjection.boundAccountIDs)
        withheld.componentToolIDs = ofRunnable(resolver.pluginProjection.componentToolIDs)
        let listed = task.workspace.map(WorkspaceCapabilityActivation.state(of:))
        withheld.listedIDs = Set((listed?.globalToolIDs ?? []) + (listed?.globalConnectorIDs ?? []))
        withheld.usableSkillIDs = Set(usable.map(\.id.uuidString))
        withheld.usableOriginSkillIDs = Set(usable.filter { CapabilityRuntimeResourceMatcher.isOrigin($0.originPackageID, in: runnable) }.map(\.id.uuidString))
        withheld.usableSkillNames = Set(usable.map { CapabilityRuntimeResourceMatcher.normalizedName($0.name) })
        let usableTools = tools.filter { !withheld.withholds($0) }
        withheld.usableToolIDs = Set(usableTools.map(\.id.uuidString))
        withheld.approvedToolIDs = Set(usableTools.filter {
            withheld.componentToolIDs.contains($0.id) || CapabilityRuntimeResourceMatcher.isOrigin($0.originPackageID, in: runnable)
        }.map(\.id.uuidString))
        withheld.usableConnectorIDs = Set(connectors.filter { !withheld.withholds($0) }.map(\.id.uuidString)
            + withheld.boundAccountIDs.map(\.uuidString))
        resolver.memo.withheld = withheld
        return resolver
    }

    private func makePromptScope(contextText: String, forcePrune: Bool) -> TaskCapabilityPromptScope {
        let shelfAvailabilityPolicy = WorkspaceShelfRuntimePolicy.resolvedShelfAvailabilityPolicy(for: task.workspace)
        let inventory = resourceInventory
        let connectors = inventory.connectors
        var tools = inventory.localTools
        let enabledPackageIDs = enabledCapabilityPackages().map(\.id)
        if Self.shouldExposeBrowserBridge(
            for: task,
            shelfAvailabilityPolicy: shelfAvailabilityPolicy
        ),
           !tools.contains(where: { $0.command == "astra-browser" }) {
            tools.append(Self.browserBridgeTool())
        }
        let skills = inventory.behaviorSkills

        let shouldPruneForRuntimeScope = Self.shouldPruneCapabilitiesForTask(
            task: task,
            contextText: contextText,
            shelfAvailabilityPolicy: shelfAvailabilityPolicy
        )
            || Self.hasRuntimeScopedCapabilities(skills: skills, connectors: connectors, localTools: tools)

        guard forcePrune || shouldPruneForRuntimeScope else {
            return makePromptScope(
                skills: skills,
                connectors: connectors,
                localTools: tools,
                prunedForBrowserTask: false,
                excludedSkillNames: [],
                enabledPackageIDs: enabledPackageIDs,
                contextText: contextText
            )
        }

        let searchableText = Self.searchableTaskText(task: task, contextText: contextText)
        // The inventory keeps one copy of each logical skill, but a resource's
        // `skill` back-reference still points at whichever copy owns it — and
        // that can be the copy dedupe discarded (a global "Jira Agent" and a
        // workspace copy of the same package component both exist; the newer
        // one wins). Matching ownership on raw object identity then orphans the
        // resource: the skill is in scope, its connector is unreachable, and no
        // wording of the request can recover it. Resolve through the logical
        // identity the user actually sees.
        let canonicalSkillsByKey = Dictionary(
            skills.map { (logicalSkillKey($0), $0) },
            uniquingKeysWith: { first, _ in first }
        )
        func canonicalSkill(_ skill: Skill?) -> Skill? {
            guard let skill else { return nil }
            return canonicalSkillsByKey[logicalSkillKey(skill)] ?? skill
        }

        var includedSkills: [Skill] = []
        var includedSkillIDs = Set<UUID>()

        func includeSkill(_ skill: Skill?) {
            // An account that stays can still name a withheld plugin's skill.
            guard let skill = canonicalSkill(skill), !memo.withheld.owns(skill),
                  includedSkillIDs.insert(skill.id).inserted else { return }
            includedSkills.append(skill)
        }

        for skill in skills where Self.shouldKeepSkill(skill, taskText: searchableText) {
            includeSkill(skill)
        }

        // A connector whose credentials the user already approved for this task
        // is settled business: they were asked about this exact connector, in
        // this exact task, and said yes. Re-deciding that from the wording of a
        // later turn is how "you have accessto jita ,, give methe data" — one
        // transposed letter — silently strips the connector the run has already
        // been using, and the agent reports it has no access to a tool the user
        // just authorized. Word overlap is a hint for discovering capabilities;
        // it is not evidence for revoking an approved one.
        //
        // This widens scope, never exposure: the projection still gates every
        // credential through `connectorCredentialExposurePolicy`, which is
        // built from these same approved labels.
        let approvedConnectorIDs = Self.approvedCredentialConnectorIDs(
            in: TaskRuntimePermissionGrants.approvedCredentialLabels(
                for: task,
                runtime: runtime,
                additionalGrants: additionalCredentialGrants
            )
        )

        let matchedConnectors = connectors.filter { connector in
            Self.matchesConnector(connector, taskText: searchableText)
        }
        let relevantConnectors = ConnectorPreflightService.preferredRuntimeConnectors(
            from: matchedConnectors,
            contextText: searchableText
        ) + connectors.filter { connector in
            approvedConnectorIDs.contains(connector.id)
                && !matchedConnectors.contains { $0.id == connector.id }
        }
        // An account several plugins bind is emitted once, wired to one of
        // them; matching it brings in every plugin that binds it, and it
        // stays for whichever of them is in scope.
        let accountOwners = pluginProjection.accountOwnerSkillIDs
        for connector in relevantConnectors {
            includeSkill(connector.skill)
            for skill in skills where accountOwners[connector.id]?.contains(skill.id) == true {
                includeSkill(skill)
            }
        }
        let includedConnectors = connectors.filter { connector in
            if relevantConnectors.contains(where: { $0.id == connector.id }) {
                return true
            }
            if let owners = accountOwners[connector.id], !owners.isDisjoint(with: includedSkillIDs) {
                return true
            }
            guard let skill = canonicalSkill(connector.skill) else { return false }
            return includedSkillIDs.contains(skill.id)
        }

        let includedLocalTools = tools.filter { tool in
            if let skill = canonicalSkill(tool.skill) {
                return includedSkillIDs.contains(skill.id)
            }
            return Self.matchesLocalTool(tool, taskText: searchableText)
        }

        let excludedNames = skills
            .filter { !includedSkillIDs.contains($0.id) }
            .map(\.name)

        // Everything in `inventory` arrived by explicit enablement — a workspace
        // capability package, an enabled global connector or tool, or a skill
        // attached to this task. Nothing here is an ambient catalog entry the
        // user has not opted into, so nothing here is the word match's to
        // revoke. It narrows what the prompt narrates; reachability is the
        // inventory itself.
        return makePromptScope(
            skills: includedSkills,
            connectors: includedConnectors,
            localTools: includedLocalTools,
            prunedForBrowserTask: true,
            excludedSkillNames: excludedNames,
            enabledPackageIDs: enabledPackageIDs.filter { packageID in
                includedSkills.contains { $0.originPackageID == packageID }
                    || Self.packageID(packageID, matchesTaskText: searchableText)
            },
            contextText: contextText,
            reachableConnectors: connectors,
            reachableLocalTools: tools,
            reachablePackageIDs: enabledPackageIDs,
            reachableBehaviorSkills: skills
        )
    }

    func resolvedScope(_ scope: TaskCapabilityResolutionScope) -> TaskCapabilityPromptScope {
        switch scope {
        case .fullInventory:
            let shelfAvailabilityPolicy = WorkspaceShelfRuntimePolicy.resolvedShelfAvailabilityPolicy(for: task.workspace)
            let inventory = resourceInventory
            let connectors = inventory.connectors
            var tools = inventory.localTools
            if Self.shouldExposeBrowserBridge(for: task, shelfAvailabilityPolicy: shelfAvailabilityPolicy),
               !tools.contains(where: { $0.command == "astra-browser" }) {
                tools.append(Self.browserBridgeTool())
            }
            return makePromptScope(
                skills: inventory.behaviorSkills,
                connectors: connectors,
                localTools: tools,
                prunedForBrowserTask: false,
                excludedSkillNames: [],
                enabledPackageIDs: enabledCapabilityPackages().map(\.id),
                contextText: ""
            )
        case .providerLaunch(let contextText):
            return promptScope(contextText: contextText)
        }
    }

    var connectorCredentialExposurePolicy: ConnectorRuntimeProjection.CredentialExposurePolicy {
        return ConnectorRuntimeProjection.CredentialExposurePolicy.approvedLabels(
            Set(TaskRuntimePermissionGrants.approvedCredentialLabels(
                for: task,
                runtime: runtime,
                additionalGrants: additionalCredentialGrants
            ))
        )
    }

    /// The task's saved snapshots this resolution may use. The task keeps all
    /// of them; a launch leaves out the ones a withheld package owns.
    private var skillSnapshots: [SkillSnapshotConfig] {
        task.skillSnapshots.filter { !memo.withheld.owns($0) }.map(memo.withheld.trimmed)
    }

    private var effectiveSkillSnapshots: [SkillSnapshotConfig] {
        let liveSnapshots = allBehaviorSkills.map { memo.withheld.trimmed(SkillSnapshotConfig(skill: $0)) }
        guard !skillSnapshots.isEmpty else { return liveSnapshots }
        guard !liveSnapshots.isEmpty else { return skillSnapshots }

        var combined = liveSnapshots
        var seenIDs = Set(liveSnapshots.compactMap(\.id))
        var seenNames = Set(liveSnapshots.map { $0.name.lowercased() })

        for snapshot in skillSnapshots {
            let hasMatchingID = snapshot.id.map { seenIDs.contains($0) } ?? false
            let nameKey = snapshot.name.lowercased()
            guard !hasMatchingID && !seenNames.contains(nameKey) else { continue }
            combined.append(snapshot)
            if let id = snapshot.id {
                seenIDs.insert(id)
            }
            seenNames.insert(nameKey)
        }

        return combined
    }

    private var detachedSkillSnapshots: [SkillSnapshotConfig] {
        guard !skillSnapshots.isEmpty else { return [] }
        let liveSkills = allBehaviorSkills
        guard !liveSkills.isEmpty else { return skillSnapshots }

        let liveIDs = Set(liveSkills.map { $0.id.uuidString })
        let liveNames = Set(liveSkills.map { $0.name.lowercased() })

        return skillSnapshots.filter { snapshot in
            if let id = snapshot.id, liveIDs.contains(id) {
                return false
            }
            return !liveNames.contains(snapshot.name.lowercased())
        }
    }

    private func makePromptScope(
        skills: [Skill],
        connectors: [Connector],
        localTools: [LocalTool],
        prunedForBrowserTask: Bool,
        excludedSkillNames: [String],
        enabledPackageIDs: [String],
        contextText: String,
        // The explicitly-enabled superset. Defaults to the narrated sets so an
        // unpruned scope is trivially its own reachability set; the pruning path
        // passes the full inventory.
        reachableConnectors: [Connector]? = nil,
        reachableLocalTools: [LocalTool]? = nil,
        reachablePackageIDs: [String]? = nil,
        reachableBehaviorSkills: [Skill]? = nil
    ) -> TaskCapabilityPromptScope {
        let effectiveReachableConnectors = reachableConnectors ?? connectors
        let effectiveReachableLocalTools = reachableLocalTools ?? localTools
        let skillIDs = Set(skills.map(\.id))
        let liveSnapshots = skills.map { memo.withheld.trimmed(SkillSnapshotConfig(skill: $0)) }
        let liveSnapshotIDs = Set(liveSnapshots.compactMap(\.id))
        let liveSnapshotNames = Set(liveSnapshots.map { $0.name.lowercased() })
        let standaloneTools = localTools.filter { $0.skill == nil }
        let standaloneSnapshots = standaloneTools.map(LocalToolSnapshotConfig.init(localTool:))
        // Resolved against the reachable set: these commands are what the
        // launched process may actually run, and a command the workspace
        // enabled stays runnable through a turn that does not mention it. When
        // no reachable set is supplied this is the unfiltered `localTools`,
        // which is what it has always been.
        let liveCLICommands = Set(
            effectiveReachableLocalTools
                .filter { $0.toolType != "mcp" && !$0.command.isEmpty }
                .map(\.command)
        )

        var detachedSnapshots = skillSnapshots.filter { snapshot in
            if let id = snapshot.id, liveSnapshotIDs.contains(id) {
                return false
            }
            guard !liveSnapshotNames.contains(snapshot.name.lowercased()) else {
                return false
            }
            if !prunedForBrowserTask {
                return true
            }
            return Self.matchesSnapshot(snapshot, taskText: Self.searchableTaskText(task: task, contextText: contextText))
        }

        if !prunedForBrowserTask {
            detachedSnapshots = self.detachedSkillSnapshots
        }

        var liveEnvVars: [String: String] = [:]
        for skill in skills {
            for (key, value) in skill.environmentVariables {
                liveEnvVars[key] = value
            }
        }

        // The process environment follows reachability, and aliases are computed
        // over the same set so `ASTRA_CONNECTORS` and the per-connector keys
        // agree with the aliases every prompt and broker route quotes.
        // `connectorCredentialExposurePolicy` is unchanged, so a connector
        // without an approved grant still contributes config and no secret.
        let defaultConnectorIDs = pluginProjection.defaultAccountIDs
        let connectorEnvVars = ConnectorRuntimeProjection(
            connectors: effectiveReachableConnectors,
            secretStore: secretStore,
            credentialExposurePolicy: connectorCredentialExposurePolicy,
            defaultConnectorIDs: defaultConnectorIDs
        )
            .environmentVariables()

        let resolver = SkillResolver(
            effectiveSnapshots: liveSnapshots + detachedSnapshots,
            detachedSnapshots: detachedSnapshots,
            standaloneToolSnapshots: standaloneSnapshots,
            liveLocalToolCommands: liveCLICommands,
            liveSkillEnvVars: liveEnvVars,
            connectorEnvVars: connectorEnvVars
        )

        let scopedTools = localTools.filter { tool in
            guard let skill = tool.skill else { return true }
            return skillIDs.contains(skill.id)
        }

        // Every reachable skill's behavior text plus the detached snapshots the
        // task carries, unfiltered by turn relevance.
        let reachableBehaviorInstructions = Self.uniqueStrings(
            ((reachableBehaviorSkills ?? skills).map(\.behaviorInstructions)
                + detachedSkillSnapshots.map(\.behaviorInstructions))
                .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        )

        return TaskCapabilityPromptScope(
            resolver: resolver,
            behaviorSkills: skills,
            connectors: connectors,
            localTools: scopedTools,
            enabledBrowserAdapters: enabledBrowserAdapters,
            prunedForBrowserTask: prunedForBrowserTask,
            excludedSkillNames: excludedSkillNames,
            enabledPackageIDs: Self.uniqueStrings(enabledPackageIDs),
            reachableConnectors: effectiveReachableConnectors,
            reachableLocalTools: reachableLocalTools ?? scopedTools,
            reachablePackageIDs: Self.uniqueStrings(reachablePackageIDs ?? enabledPackageIDs),
            reachableBehaviorInstructions: reachableBehaviorInstructions,
            defaultConnectorIDs: defaultConnectorIDs
        )
    }

    private static func packageID(_ packageID: String, matchesTaskText taskText: String) -> Bool {
        guard packageID == "github-workflow" else { return false }
        let tokens = taskTextTokens(taskText)
        let tokenSet = Set(tokens)
        if !tokenSet.isDisjoint(with: ["github", "ci", "pr", "prs"]) {
            return true
        }
        return taskTextContainsTokenPhrase(tokens, matching: ["pull", "request"])
            || taskTextContainsTokenPhrase(tokens, matching: ["pull", "requests"])
            || taskTextContainsTokenPhrase(tokens, matching: ["workflow", "run"])
            || taskTextContainsTokenPhrase(tokens, matching: ["workflow", "runs"])
            || taskTextContainsQualifiedIssueReference(tokens)
    }

    private static func taskTextTokens(_ taskText: String) -> [String] {
        normalizedSearchText(taskText).split(separator: " ").map(String.init)
    }

    private static func taskTextContainsTokenPhrase(_ tokens: [String], matching phrase: [String]) -> Bool {
        guard !phrase.isEmpty, tokens.count >= phrase.count else { return false }
        for startIndex in 0...(tokens.count - phrase.count) {
            if tokens[startIndex..<(startIndex + phrase.count)].elementsEqual(phrase) {
                return true
            }
        }
        return false
    }

    private static func taskTextContainsQualifiedIssueReference(_ tokens: [String]) -> Bool {
        let issueTokens: Set<String> = ["issue", "issues"]
        for index in tokens.indices where issueTokens.contains(tokens[index]) {
            let previous = index > tokens.startIndex ? tokens[index - 1] : nil
            let next = index < tokens.index(before: tokens.endIndex) ? tokens[index + 1] : nil
            if previous == "gh" || next == "gh" {
                return true
            }
        }
        return false
    }

    private static func uniqueStrings(_ values: [String]) -> [String] {
        var seen: Set<String> = []
        return values.filter { seen.insert($0).inserted }
    }

    private static func shouldPruneCapabilitiesForTask(
        task: AgentTask,
        contextText: String,
        shelfAvailabilityPolicy: ShelfAvailabilityPolicy? = nil
    ) -> Bool {
        let text = searchableTaskText(task: task, contextText: contextText)
        guard !text.isEmpty else { return false }
        if shouldExposeBrowserBridge(
            for: task,
            shelfAvailabilityPolicy: shelfAvailabilityPolicy
        ),
           browserIntentTerms.contains(where: { text.contains($0) }) {
            return true
        }
        if hasStandaloneArtifactIntent(text) {
            return true
        }
        return false
    }

    private static func hasRuntimeScopedCapabilities(
        skills: [Skill],
        connectors: [Connector],
        localTools: [LocalTool]
    ) -> Bool {
        if !connectors.isEmpty || !localTools.isEmpty {
            return true
        }

        return skills.contains { skill in
            !skill.allowedTools.isEmpty
                || !skill.disallowedTools.isEmpty
                || !skill.customTools.isEmpty
                || !skill.environmentKeys.isEmpty
        }
    }

    private static func hasStandaloneArtifactIntent(_ text: String) -> Bool {
        let hasAction = artifactActionTerms.contains { text.contains($0) }
        let hasTarget = artifactTargetTerms.contains { text.contains($0) }
        return hasAction && hasTarget
    }

    /// The page that the person gave to the task counts also when it is empty or
    /// off screen, and whatever the turn is about.
    static func shouldExposeBrowserBridge(
        for task: AgentTask,
        shelfAvailabilityPolicy: ShelfAvailabilityPolicy? = nil
    ) -> Bool {
        guard canPresentBrowserShelf(for: task, shelfAvailabilityPolicy: shelfAvailabilityPolicy) else { return false }
        return ShelfBrowserBridgeRegistry.shared
            .promptState(for: task.id, ownerID: ShelfBrowserOwner(task).modelID).isExposed
    }

    private static func canPresentBrowserShelf(
        for task: AgentTask,
        shelfAvailabilityPolicy: ShelfAvailabilityPolicy? = nil
    ) -> Bool {
        WorkspaceShelfRuntimePolicy.canPresentBrowserShelf(
            for: task.workspace,
            shelfAvailabilityPolicy: shelfAvailabilityPolicy
        )
    }

    private static func browserBridgeTool() -> LocalTool {
        LocalTool(
            name: "Shelf Browser Control",
            toolDescription: "Controls ASTRA's current Shelf browser session through ASTRA_BROWSER_URL. Analyze uses v2 by default; verify outcomeVerified after actions.",
            icon: "globe",
            toolType: "cli",
            command: "astra-browser"
        )
    }

    /// Connector IDs named by approved credential labels of the form
    /// `connector:<uuid>:<CREDENTIAL_KEY>`. Labels that are not connector
    /// scoped (a bare `GCP_PROJECT`, say) carry no connector identity and are
    /// ignored here.
    /// Connectors whose credentials the user has already approved for this run,
    /// read back out of the `connector:<id>:<key>` grant labels.
    static func approvedCredentialConnectorIDs(in labels: [String]) -> Set<UUID> {
        Set(labels.compactMap { label -> UUID? in
            let parts = label.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
            guard parts.count == 3, parts[0] == "connector" else { return nil }
            return UUID(uuidString: String(parts[1]))
        })
    }

    private static func shouldKeepSkill(_ skill: Skill, taskText: String) -> Bool {
        if Skill.isBuiltInName(skill.name) {
            return true
        }
        return matchesSkill(skill, taskText: taskText)
    }

    private static func matchesSkill(_ skill: Skill, taskText: String) -> Bool {
        if skill.connectors.contains(where: { matchesConnector($0, taskText: taskText) }) {
            return true
        }
        if skill.localTools.contains(where: { matchesLocalTool($0, taskText: taskText) }) {
            return true
        }
        return matchesCapabilityText(
            [
                skill.name,
                skill.skillDescription
            ].joined(separator: " "),
            taskText: taskText
        )
    }

    private static func matchesConnector(_ connector: Connector, taskText: String) -> Bool {
        let normalizedTask = normalizedSearchText(taskText)
        guard !normalizedTask.isEmpty else { return false }
        let serviceType = normalizedSearchText(connector.serviceType)
        let aliases = serviceAliases[serviceType] ?? [serviceType]
        if aliases.contains(where: { containsTokenPhrase(normalizedTask, phrase: $0) }) {
            return true
        }

        if serviceType == "jira" {
            if taskText.range(
                of: #"\b[A-Z][A-Z0-9]{1,15}-[0-9]+\b"#,
                options: .regularExpression
            ) != nil {
                return true
            }
            let configuredProjects = jiraProjectKeys(
                connector.config["JIRA_PROJECTS"] ?? ""
            )
            if jiraProjectKeyMentioned(
                in: taskText,
                configuredProjects: configuredProjects
            ) {
                return true
            }
        }

        if let host = URL(string: connector.baseURL)?.host,
           !host.isEmpty,
           containsTokenPhrase(normalizedTask, phrase: normalizedSearchText(host)) {
            return true
        }

        return matchesCapabilityText(
            [
                connector.name,
                connector.serviceType,
                connector.connectorDescription,
                connector.baseURL
            ].joined(separator: " "),
            taskText: taskText
        )
    }

    private static func matchesLocalTool(_ tool: LocalTool, taskText: String) -> Bool {
        matchesCapabilityText(
            [
                tool.name,
                tool.command,
                tool.toolDescription,
                tool.arguments
            ].joined(separator: " "),
            taskText: taskText
        )
    }

    private static func matchesSnapshot(_ snapshot: SkillSnapshotConfig, taskText: String) -> Bool {
        let connectorText = snapshot.connectorSnapshots?
            .map { connector in
                [
                    connector.name,
                    connector.serviceType,
                    connector.description,
                    connector.baseURL
                ].joined(separator: " ")
            }
            .joined(separator: " ") ?? ""
        let localToolText = snapshot.localToolSnapshots?
            .map { tool in
                [
                    tool.name,
                    tool.command,
                    tool.description
                ].joined(separator: " ")
            }
            .joined(separator: " ") ?? ""

        return matchesCapabilityText(
            [
                snapshot.name,
                snapshot.description,
                connectorText,
                localToolText
            ].joined(separator: " "),
            taskText: taskText
        )
    }

    private static func matchesCapabilityText(_ capabilityText: String, taskText: String) -> Bool {
        let capability = normalizedSearchText(capabilityText)
        guard !capability.isEmpty else { return false }
        let taskTokens = searchTokens(taskText)
        guard !taskTokens.isEmpty else { return false }
        let capabilityTokens = searchTokens(capability)
        return !taskTokens.isDisjoint(with: capabilityTokens)
    }

    private static func searchableTaskText(task: AgentTask, contextText: String) -> String {
        let currentTurn = contextText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !currentTurn.isEmpty {
            return normalizedSearchText(currentTurn)
        }
        return normalizedSearchText(TaskContextStateManager.activeObjectiveText(for: task))
    }

    private static func containsTokenPhrase(_ normalizedText: String, phrase: String) -> Bool {
        let normalizedPhrase = normalizedSearchText(phrase)
        guard !normalizedPhrase.isEmpty else { return false }
        return " \(normalizedText) ".contains(" \(normalizedPhrase) ")
    }

    private static func jiraProjectKeys(_ raw: String) -> Set<String> {
        Set(
            raw.split { !$0.isLetter && !$0.isNumber && $0 != "_" && $0 != "-" }
                .map { $0.uppercased() }
                .filter { !$0.isEmpty }
        )
    }

    private static func jiraProjectKeyMentioned(
        in text: String,
        configuredProjects: Set<String>
    ) -> Bool {
        guard !configuredProjects.isEmpty else { return false }
        let tokens = text
            .split { !$0.isLetter && !$0.isNumber && $0 != "_" && $0 != "-" }
            .map { $0.uppercased() }
        return tokens.contains(where: configuredProjects.contains)
    }

    private static func normalizedSearchText(_ text: String) -> String {
        text
            .lowercased()
            .replacingOccurrences(of: #"[^a-z0-9]+"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func searchTokens(_ text: String) -> Set<String> {
        let normalized = normalizedSearchText(text)
        var tokens = Set<String>()
        for token in normalized.split(separator: " ").map(String.init) {
            if token == "pr" || token == "prs" {
                tokens.insert("pr")
                tokens.insert("prs")
                continue
            }
            guard token.count >= 3, !genericCapabilityTokens.contains(token) else { continue }
            tokens.insert(token)
            if token.count > 4, token.hasSuffix("s") {
                tokens.insert(String(token.dropLast()))
            }
        }
        if normalized.contains("pull request") || normalized.contains("pull requests") {
            tokens.insert("pr")
            tokens.insert("prs")
        }
        return tokens
    }

    private static let browserIntentTerms: [String] = [
        "browser",
        "page",
        "website",
        "webpage",
        "web page",
        "current site",
        "current tab",
        "email",
        "emails",
        "mail",
        "inbox",
        "outlook",
        "link",
        "url",
        "google docs",
        "google drive",
        "drive",
        "document",
        "doc",
        "open "
    ]

    private static let artifactActionTerms: [String] = [
        "build",
        "create",
        "deliver",
        "develop",
        "generate",
        "implement",
        "make",
        "produce",
        "render",
        "scaffold",
        "write"
    ]

    private static let artifactTargetTerms: [String] = [
        "app",
        "artifact",
        "demo",
        "design",
        "doc",
        "document",
        "file",
        "homepage",
        "html",
        "javascript",
        "js",
        "landing page",
        "mockup",
        "page",
        "prototype",
        "report",
        "site",
        "web page",
        "webpage",
        "website"
    ]

    private static let genericCapabilityTokens: Set<String> = [
        "agent",
        "and",
        "api",
        "app",
        "after",
        "before",
        "browser",
        "capability",
        "check",
        "cloud",
        "code",
        "content",
        "create",
        "current",
        "data",
        "delete",
        "deliver",
        "develop",
        "doc",
        "document",
        "docker",
        "download",
        "drive",
        "file",
        "files",
        "for",
        "forward",
        "from",
        "generate",
        "get",
        "google",
        "implement",
        "inspect",
        "list",
        "local",
        "look",
        "manage",
        "make",
        "must",
        "open",
        "only",
        "page",
        "produce",
        "project",
        "query",
        "read",
        "render",
        "reply",
        "resource",
        "resources",
        "scaffold",
        "search",
        "service",
        "shared",
        "show",
        "summarize",
        "summary",
        "task",
        "the",
        "this",
        "through",
        "tool",
        "tools",
        "use",
        "user",
        "via",
        "web",
        "when",
        "with",
        "work",
        "workflow",
        "workspace",
        "write"
    ]

    private static let serviceAliases: [String: [String]] = [
        "jira": ["jira", "atlassian"],
        "github": ["github", "gh"],
        "gcp": ["gcp", "google cloud", "bigquery"],
        "slack": ["slack"],
        "outlook": ["outlook", "microsoft 365"],
        "graph": ["microsoft graph", "graph mail"]
    ]
}

/// Two different questions get asked of a capability scope, and conflating them
/// is what makes an enabled capability unusable.
///
/// *What should this turn read about?* — `behaviorSkills` / `connectors` /
/// `localTools`. Turn-relevance narrowing answers this, and it should: a task
/// summarizing an Outlook thread has no business carrying Jira's instructions.
///
/// *What is this task allowed to reach?* — `reachableConnectors` /
/// `reachableLocalTools` / `reachablePackageIDs`. Only explicit enablement
/// answers this: the workspace's capability packages, its enabled global
/// connectors and tools, and the task's own attached skills. Word overlap with
/// the turn is evidence about attention, never about authorization.
///
/// Runtime wiring — host-control routes, connector environment, command
/// allowlists, broker sessions — reads the reachable sets. Prompt text reads
/// the narrated ones. A capability the user switched on therefore stays
/// callable through a turn that never happens to name it, while the prompt
/// stays focused on what the turn is actually about.
///
/// Widening reachability does not widen secret egress: every credential still
/// passes `ConnectorRuntimeProjection.canExposeCredential`, which is built from
/// approved grants and knows nothing about any of these sets.
struct TaskCapabilityPromptScope {
    private(set) var resolver: SkillResolver
    let behaviorSkills: [Skill]
    let connectors: [Connector]
    let localTools: [LocalTool]
    let enabledBrowserAdapters: [String]
    let prunedForBrowserTask: Bool
    let excludedSkillNames: [String]
    let enabledPackageIDs: [String]
    let reachableConnectors: [Connector]
    let reachableLocalTools: [LocalTool]
    let reachablePackageIDs: [String]
    /// Behavior instructions for every reachable skill, not only the narrated
    /// ones. `resolver.effectiveSnapshots` is the narrated subset by
    /// construction, so offered-tier derivation has to read this instead: a
    /// package whose host-control dependency is declared only in a skill's
    /// behavior text otherwise loses its route on every turn that prunes the
    /// skill, which is the same reachability-follows-narration bug one layer
    /// down.
    let reachableBehaviorInstructions: [String]
    /// The accounts the workspace's plugin bindings mark as their service's
    /// default (`PluginRuntimeProjection.defaultAccountIDs`), so every
    /// `ASTRA_CONNECTORS` built from this scope marks the same ones.
    let defaultConnectorIDs: Set<UUID>

    /// The browser bridge is wired for this run. Reachability-wide, because
    /// attaching a route the turn never named costs nothing.
    var exposesBrowserBridge: Bool {
        reachableLocalTools.contains { $0.command == "astra-browser" }
    }

    /// This turn cannot proceed without the browser bridge. Narration-keyed,
    /// because the answer reroutes the run to a runtime that can carry the
    /// transport — a consequence an enabled-but-unmentioned local tool must not
    /// be able to trigger on every turn of the workspace.
    var requiresBrowserBridge: Bool {
        localTools.contains { $0.command == "astra-browser" }
    }

    /// Capabilities the task can call but whose instructions this turn's prompt
    /// leaves out. The agent is told these exist so it does not conclude from a
    /// silent prompt that it has no access.
    var reachableButNotNarratedConnectors: [Connector] {
        let narrated = Set(connectors.map(\.id))
        return reachableConnectors.filter { !narrated.contains($0.id) }
    }
}

extension TaskCapabilityPromptScope {
    /// The same scope with its reachable connectors' environment projected
    /// again under `policy`, so a credential approved after capture is in the
    /// process environment, not only in the launch metadata.
    func reprojectingConnectorEnvironment(
        policy: ConnectorRuntimeProjection.CredentialExposurePolicy,
        secretStore: SecretStore
    ) -> TaskCapabilityPromptScope {
        var scope = self
        scope.resolver = SkillResolver(
            effectiveSnapshots: resolver.effectiveSnapshots,
            detachedSnapshots: resolver.detachedSnapshots,
            standaloneToolSnapshots: resolver.standaloneToolSnapshots,
            liveLocalToolCommands: resolver.liveLocalToolCommands,
            liveSkillEnvVars: resolver.liveSkillEnvVars,
            connectorEnvVars: ConnectorRuntimeProjection(
                connectors: reachableConnectors,
                secretStore: secretStore,
                credentialExposurePolicy: policy,
                defaultConnectorIDs: defaultConnectorIDs
            ).environmentVariables()
        )
        return scope
    }
}
