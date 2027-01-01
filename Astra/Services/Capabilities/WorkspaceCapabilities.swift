import Foundation
import ASTRACore
import ASTRAModels

struct WorkspaceCapabilities {
    let workspace: Workspace
    let globalSkills: [Skill]
    let globalConnectors: [Connector]
    let globalTools: [LocalTool]
    /// Preloaded catalog package definitions. When non-nil, package-derived
    /// resource resolution reads this in-memory list instead of scanning the
    /// Capabilities directory — this is what keeps SwiftUI `body` callers (the
    /// right rail) off the synchronous filesystem path on every re-evaluation.
    /// `nil` falls back to the filesystem-backed matcher cache for callers
    /// (runtime launch, tests) that have no preloaded list.
    let packageDefinitions: [PluginPackage]?
    let approvalRecords: [CapabilityApprovalRecord]?
    /// Optional pre-resolved pack policy paired with `packageDefinitions`.
    /// Body-path callers pass their cached policy here so capability resolution
    /// can apply pack visibility without triggering catalog I/O.
    let packPolicy: PackResolvedPolicy?
    private var projectedResources: PluginRuntimeProjection?

    init(
        workspace: Workspace,
        globalSkills: [Skill] = [],
        globalConnectors: [Connector] = [],
        globalTools: [LocalTool] = [],
        packageDefinitions: [PluginPackage]? = nil,
        approvalRecords: [CapabilityApprovalRecord]? = nil,
        packPolicy: PackResolvedPolicy? = nil
    ) {
        self.workspace = workspace
        self.globalSkills = globalSkills
        self.globalConnectors = globalConnectors
        self.globalTools = globalTools
        self.packageDefinitions = packageDefinitions
        self.approvalRecords = approvalRecords
        self.packPolicy = packPolicy
    }

    var workspaceSkills: [Skill] {
        sortedSkills(workspace.skills.filter { !$0.isGlobal && !$0.isSystemBuiltIn })
    }

    /// `workspaceSkills` as a person browses them: without a row restored
    /// under a universal skill's name (`Skill.isHiddenFromCapabilityLists`).
    /// Lists only; what is active and what a saved ID resolves to stay
    /// `workspaceSkills`.
    var listedWorkspaceSkills: [Skill] {
        workspaceSkills.filter { !$0.isHiddenFromCapabilityLists }
    }

    /// A workspace's own skill rows, for a screen that lists just those:
    /// without the universal skills and the rows restored under their names.
    static func listedSkillRows(of workspace: Workspace) -> [Skill] {
        workspace.skills.filter { !$0.isHiddenFromCapabilityLists }
    }

    /// What a routine or template editor offers to pick from: `skills`, less
    /// the rows restored under a universal skill's name, except one already
    /// selected, which stays so it can be seen and unselected. Only those
    /// rows: `skills` is `routineSkills`, which already decides what else is
    /// offered (a plugin's skill may carry a universal skill's name). Saving
    /// and firing keep resolving against the full list, so a saved ID is
    /// never dropped for being hidden.
    static func offeredForSelection(_ skills: [Skill], selected: Set<String>) -> [Skill] {
        skills.filter { !$0.isBareRestoredBuiltIn || selected.contains($0.id.uuidString) }
    }

    /// What the composer offers and, for a new task, attaches when the
    /// request names it: `activeSkills`, less the rows restored under a
    /// universal skill's name. Such a row is a universal skill under another
    /// name, and those are not attached to new tasks. Whatever already names
    /// one keeps it: a task's pins, a routine, a template's defaults.
    var composerSkills: [Skill] {
        activeSkills.filter { !$0.isBareRestoredBuiltIn }
    }

    /// The composer's capability menu: what the composer offers (the
    /// workspace's listed rows while nothing is offered), with what the task
    /// already pins merged in, so a pinned row the composer no longer offers
    /// stays visible and can be removed.
    static func composerMenuSkills(offered: [Skill], workspace: Workspace?, pinned: [Skill]) -> [Skill] {
        let configured = offered.isEmpty ? (workspace.map { listedSkillRows(of: $0) } ?? []) : offered
        var seen = Set<UUID>()
        return (configured + pinned).filter { seen.insert($0.id).inserted }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    var enabledGlobalSkills: [Skill] {
        let enabledIDs = Set(workspace.enabledGlobalSkillIDs)
        return sortedSkills(globalSkills.filter {
            enabledIDs.contains($0.id.uuidString) && !$0.isSystemBuiltIn
        })
    }

    var availableGlobalSkills: [Skill] {
        sortedSkills(globalSkills.filter { globalSkill in
            !globalSkill.isSystemBuiltIn &&
            !workspaceSkills.contains { $0.id == globalSkill.id }
        })
    }

    /// A row an activation names as a component's override is on exactly
    /// while that activation is (the projection brings it in), so it never
    /// counts as one of the workspace's own, nor as a shared row the
    /// workspace lists: a list may still name it (the Shared Library turns
    /// one on), and that must not keep it on after its plugin is off.
    var activeSkills: [Skill] {
        let overriding = WorkspaceCapabilityActivation.overridingRowIDs(of: workspace)
        let ambient = (workspaceSkills + enabledGlobalSkills).filter {
            !overriding.contains($0.id) && WorkspaceCapabilityActivation.permitsPendingLegacyResource($0.originPackageID, id: $0.id,
                shared: $0.isGlobal, kind: .skill, in: workspace)
        }
        return uniqueSkills(ambient + enabledPackageSkills)
    }

    /// The skills a routine or a template's defaults can name: the ones the
    /// scheduler resolves when the routine fires, plugin skills included, so
    /// nothing offered for selection drops out of the run.
    static func routineSkills(in workspace: Workspace, globalSkills: [Skill]) -> [Skill] {
        WorkspaceCapabilities(workspace: workspace, globalSkills: globalSkills).activeSkills
    }

    /// The same, against a catalog an editor loaded once
    /// (`RoutineSkillCatalog`), so its `body` never scans the library.
    static func routineSkills(in workspace: Workspace, globalSkills: [Skill], catalog: RoutineSkillCatalog) -> [Skill] {
        WorkspaceCapabilities(
            workspace: workspace,
            globalSkills: globalSkills,
            packageDefinitions: catalog.packages,
            approvalRecords: catalog.approvalRecords,
            packPolicy: catalog.packPolicy
        ).activeSkills
    }

    var workspaceConnectors: [Connector] {
        sortedConnectors(workspace.connectors.filter { !$0.isGlobal })
    }

    var enabledGlobalConnectors: [Connector] {
        let enabledIDs = Set(workspace.enabledGlobalConnectorIDs)
        return sortedConnectors(globalConnectors.filter {
            enabledIDs.contains($0.id.uuidString)
        })
    }

    var availableGlobalConnectors: [Connector] {
        sortedConnectors(globalConnectors.filter { globalConnector in
            !workspaceConnectors.contains { $0.id == globalConnector.id }
        })
    }

    var activeConnectors: [Connector] {
        let enabledGlobalIDs = Set(workspace.enabledGlobalConnectorIDs)
        let attached = activeSkills.flatMap(\.connectors).filter { connector in
            if connector.isGlobal {
                return enabledGlobalIDs.contains(connector.id.uuidString)
            }
            return connector.workspace?.id == workspace.id
        }
        // An account is in scope only through its binding, so turning its
        // plugin off, removing the plugin or dropping the component takes it
        // out: a row bound here, or a workspace row a plugin created. A
        // shared row this workspace listed itself stays an authored choice
        // (`bindingOnlyAccountIDs`, as the runtime does in
        // `TaskCapabilityResolver.allConnectors`).
        let bindingOnly = WorkspaceCapabilityActivation.bindingOnlyAccountIDs(of: workspace)
        let authored = (workspaceConnectors + attached).filter { !Self.isPluginAccount($0) }
            + enabledGlobalConnectors
        let switchedOff = ConnectionSwitch.offAccountIDs(in: workspace)
        return uniqueConnectors((authored.filter { !bindingOnly.contains($0.id) } + projection.connectors)
            .filter { !switchedOff.contains($0.id) })
    }

    /// A workspace row a plugin created for one of its connector components,
    /// while an activation binds it or its plugin is still added there (a
    /// dropped component's account stays out). A stamped row nothing owns,
    /// one the migration couldn't bind or one Remove left stamped because
    /// its credentials couldn't be copied out, is the person's.
    static func isPluginAccount(_ connector: Connector) -> Bool {
        let pluginID = (connector.originPackageID ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !connector.isGlobal, !pluginID.isEmpty else { return false }
        if connector.accountBindings.contains(where: { !$0.isDeleted && $0.activation.map { !$0.isDeleted } == true }) {
            return true
        }
        return connector.workspace.map {
            WorkspaceCapabilityActivation.activation(for: pluginID, in: $0) != nil
                || WorkspaceCapabilityActivation.isPluginOriginDisabled(pluginID, in: $0)
        } ?? false
    }

    /// Connector rows bound as accounts to any of this workspace's
    /// activations, on or off.
    var boundAccountIDs: Set<UUID> {
        WorkspaceCapabilityActivation.boundAccountIDs(of: workspace)
    }

    var workspaceTools: [LocalTool] {
        sortedTools(workspace.localTools.filter { !$0.isGlobal })
    }

    var enabledGlobalTools: [LocalTool] {
        let enabledIDs = Set(workspace.enabledGlobalToolIDs)
        return sortedTools(globalTools.filter {
            enabledIDs.contains($0.id.uuidString)
        })
    }

    var availableGlobalTools: [LocalTool] {
        sortedTools(globalTools.filter { globalTool in
            !workspaceTools.contains { $0.id == globalTool.id }
        })
    }

    var activeTools: [LocalTool] {
        let overriding = WorkspaceCapabilityActivation.overridingRowIDs(of: workspace)
        let ambient = (workspaceTools + activeSkills.flatMap(\.localTools) + enabledGlobalTools)
            .filter {
                !overriding.contains($0.id) && WorkspaceCapabilityActivation.permitsPendingLegacyResource($0.originPackageID, id: $0.id,
                    shared: $0.isGlobal, kind: .tool, in: workspace)
            }
        return uniqueTools(ambient + projection.tools)
    }

    private var enabledPackages: [PluginPackage] {
        if let packageDefinitions {
            return CapabilityRuntimeResourceMatcher.enabledPackages(
                for: workspace,
                in: packageDefinitions,
                approvalRecords: approvalRecords,
                packPolicy: packPolicy
            )
        }
        return CapabilityRuntimeResourceMatcher.enabledPackages(
            for: workspace,
            approvalRecords: approvalRecords,
            packPolicy: packPolicy
        )
    }

    /// The enabled plugins' skills, tools and bound accounts, derived from
    /// this workspace's activations.
    var projection: PluginRuntimeProjection {
        projectedResources ?? PluginRuntimeProjection.project(workspace: workspace, packages: enabledPackages, definitions: packageDefinitions)
    }

    /// A single render owns these detached resources; ordinary runtime callers
    /// retain live resolution. Never retain this across a workspace mutation.
    func snapshotForPresentation() -> Self {
        var copy = self
        copy.projectedResources = projection
        return copy
    }

    private var enabledPackageSkills: [Skill] {
        projection.skills
    }

    private func uniqueSkills(_ skills: [Skill]) -> [Skill] {
        var seen = Set<UUID>()
        return sortedSkills(skills.filter { seen.insert($0.id).inserted })
    }

    private func uniqueConnectors(_ connectors: [Connector]) -> [Connector] {
        var seen = Set<UUID>()
        return sortedConnectors(connectors.filter { seen.insert($0.id).inserted })
    }

    private func uniqueTools(_ tools: [LocalTool]) -> [LocalTool] {
        var seen = Set<UUID>()
        return sortedTools(tools.filter { seen.insert($0.id).inserted })
    }

    private func sortedSkills(_ skills: [Skill]) -> [Skill] {
        skills.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    private func sortedConnectors(_ connectors: [Connector]) -> [Connector] {
        connectors.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    private func sortedTools(_ tools: [LocalTool]) -> [LocalTool] {
        tools.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }
}
