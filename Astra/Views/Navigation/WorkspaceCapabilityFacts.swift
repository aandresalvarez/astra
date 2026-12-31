import Foundation
import ASTRACore
import ASTRAModels

/// What one workspace has, as plain values: every capability, connection, skill
/// and tool that its tasks can use, and what it keeps while it is off.
///
/// The number on the tab, the card of the Overview and the switches of the
/// Capabilities page come from one value of this type, so they cannot disagree.
/// What is on is read from the rules a task uses (`WorkspaceCapabilities`), and
/// never from what somebody asked a switch to do.
struct WorkspaceCapabilityFacts: Equatable {
    /// An account of a capability, as this workspace knows it.
    struct Connection: Identifiable, Equatable {
        let id: UUID
        let name: String
        let address: String
        let isOn: Bool
        /// Tasks use it when they do not name another one.
        let isDefault: Bool
        /// Where tasks look first. Nil for a service without projects.
        var projects: Projects?
        /// The Google Cloud project of its settings, or "".
        var cloudProject = ""
        /// Why tasks do not get it although it is on.
        var obstacle: CapabilityConnectionObstacle?
    }

    /// The projects a workspace chose, and the ones it gets when it chose none.
    struct Projects: Equatable {
        var here = ""
        var everywhere = ""

        var inUse: String { here.isEmpty ? everywhere : here }
    }

    enum Source: Equatable {
        case package(takesConnections: Bool)
        /// Something a person made: a row in the store, and not a package. A
        /// shared one can be turned off here. The workspace's own one is on
        /// for as long as it exists.
        case own(CapabilityOwnKind, UUID, isShared: Bool)
    }

    /// Why tasks do not get something that is on.
    enum Obstacle: Equatable {
        /// The library has a version that this workspace did not accept yet.
        case awaitsUpdate
        /// The library of this Mac does not have it.
        case missing
        /// A policy hides it from every list.
        case hidden
        /// A policy leaves it in the lists, and no task may use it.
        case stopped
        /// Of a connection that a person made, which has no capability.
        case connection(CapabilityConnectionObstacle)
    }

    struct Item: Identifiable, Equatable {
        /// The ID of the package. A skill, connection or tool that a person made
        /// has its kind and its own ID, such as `connector.<uuid>`.
        let id: String
        let name: String
        let symbolName: String
        let detail: String
        let source: Source
        let isOn: Bool
        var obstacle: Obstacle?
        var connections: [Connection] = []
        /// "1 skill, 3 tools".
        var includes = ""

        var takesConnections: Bool { source == .package(takesConnections: true) }

        /// A thing that only this workspace has is on for as long as it exists,
        /// and what this Mac does not have cannot be turned at all.
        var canSwitch: Bool {
            if case .own(_, _, let isShared) = source { return isShared }
            return obstacle != .missing
        }
    }

    /// By name.
    var items: [Item] = []

    var isEmpty: Bool { items.isEmpty }

    func item(_ id: String) -> Item? { items.first { $0.id == id } }

    /// What the tab counts and the Overview names. A capability that is on and
    /// cannot be listed there by a name is left to
    /// `WorkspaceHomeCapabilityRow.unlistedEnabledCount`.
    var homeRows: [WorkspaceHomeCapabilityRow] {
        items.filter { $0.isOn && $0.obstacle != .missing && $0.obstacle != .hidden }.map {
            WorkspaceHomeCapabilityRow(id: $0.id, name: $0.name, icon: $0.symbolName, summary: $0.includes)
        }
    }

    /// By name, as the Finder sorts: 2 comes before 10. The ID decides between
    /// equal names, so two of them never change places.
    static func isBefore(_ one: (name: String, id: String), _ other: (name: String, id: String)) -> Bool {
        let order = one.name.localizedStandardCompare(other.name)
        return order == .orderedSame ? one.id < other.id : order == .orderedAscending
    }

    static func ownID(_ kind: CapabilityOwnKind, _ id: UUID) -> String {
        let prefix = switch kind {
        case .skill: "skill"
        case .connector: "connector"
        case .tool: "tool"
        }
        return "\(prefix).\(id.uuidString.lowercased())"
    }
}

extension WorkspaceCapabilityFacts {
    /// Rows without anything behind them, for a header or an Overview that
    /// stands alone.
    init(listing rows: [WorkspaceHomeCapabilityRow]) {
        items = rows.map {
            Item(
                id: $0.id, name: $0.name, symbolName: $0.icon, detail: "",
                source: .package(takesConnections: false), isOn: true, includes: $0.summary
            )
        }
    }
}

// MARK: - From the store

@MainActor
extension WorkspaceCapabilityFacts {
    /// Reads the activations and rows of `workspace`, which are in memory, and
    /// the catalog the caller loaded. No disk and no Keychain.
    init(
        workspace: Workspace,
        globalSkills: [Skill],
        globalConnectors: [Connector],
        globalTools: [LocalTool],
        catalog: ApprovedCapabilitiesSnapshot
    ) {
        let packages = catalog.packages.isEmpty ? PluginCatalog.builtInPackages : catalog.packages
        let capabilities = WorkspaceCapabilities(
            workspace: workspace,
            globalSkills: globalSkills,
            globalConnectors: globalConnectors,
            globalTools: globalTools,
            packageDefinitions: packages,
            // With them nothing here reads the approvals folder.
            approvalRecords: catalog.records,
            packPolicy: catalog.packPolicy
        ).snapshotForPresentation()
        let policy = CapabilityCatalogPolicyContext.currentUser(
            workspace: workspace, approvalRecords: catalog.records, packPolicy: catalog.packPolicy
        )
        let entries = WorkspaceActiveCapabilities.entries(
            workspace: workspace, capabilities: capabilities, catalogPackages: packages, policyContext: policy
        )

        let given = Given(capabilities)

        var items = entries.map { entry in
            Self.ownSkillID(entry.package).map {
                Self.ownSkill(entry.package, id: $0, isOn: true)
            } ?? Self.packageItem(entry.package, isOn: true, obstacle: nil, workspace: workspace, given: given)
        }
        items += Self.unlistedPackages(
            in: workspace, packages: packages, listed: Set(items.map(\.id)), policy: policy, given: given
        )
        items += Self.ownRows(capabilities: capabilities, listed: items, packages: packages)
        self.items = items.sorted { Self.isBefore(($0.name, $0.id), ($1.name, $1.id)) }
    }

    /// What a task gets, for the reasons of what it does not get.
    private struct Given {
        let accounts: [UUID: Connector]
        /// By the rules of a run, but for the address.
        let connections: Set<UUID>
        /// Capabilities that are on and that a policy stops.
        let stopped: Set<String>

        @MainActor
        init(_ capabilities: WorkspaceCapabilities) {
            let workspace = capabilities.workspace
            let bound = WorkspaceCapabilityActivation.activations(of: workspace)
                .flatMap(\.bindings).filter { !$0.isDeleted }.compactMap(\.account)
            accounts = Dictionary(
                (bound + workspace.connectors + capabilities.globalConnectors).filter { !$0.isDeleted }.map { ($0.id, $0) },
                uniquingKeysWith: { first, _ in first }
            )
            connections = Set(capabilities.activeConnectors.map(\.id))
            guard let policy = capabilities.packPolicy, policy.affectsCapabilityRuntimeExposure else {
                stopped = []
                return
            }
            func enabled(_ policy: PackResolvedPolicy) -> Set<String> {
                Set(CapabilityRuntimeResourceMatcher.enabledPackages(
                    for: workspace, in: capabilities.packageDefinitions ?? [],
                    approvalRecords: capabilities.approvalRecords, packPolicy: policy
                ).map(\.id))
            }
            stopped = enabled(.empty).subtracting(enabled(policy))
        }
    }

    private static func packageItem(
        _ package: PluginPackage, isOn: Bool, obstacle: Obstacle?, workspace: Workspace, given: Given
    ) -> Item {
        let activation = WorkspaceCapabilityActivation.activation(for: package.id, in: workspace)
        let awaitsUpdate = isOn && activation.map { PluginRuntimeProjection.awaitsUpdate($0, to: package) } == true
        // The rule of the services, which is the one a task has.
        let connections = CapabilityCatalogActionService().connections(of: package, in: workspace).map { here in
            let account = given.accounts[here.id]
            var reason = here.isOn
                ? account.flatMap { CapabilityConnectionObstacle.of($0, componentID: here.componentID, package: package) }
                : nil
            // Another capability, or the list of shared connections, can still
            // bring it to a task.
            if reason == .signsInAnotherWay, given.connections.contains(here.id) {
                reason = account.flatMap { CapabilityConnectionObstacle.of($0, componentID: "", package: nil) }
            }
            return Connection(
                id: here.id, name: here.name, address: here.address, isOn: here.isOn, isDefault: here.isDefault,
                projects: here.takesProjects ? Projects(here: here.projects, everywhere: here.ownProjects) : nil,
                cloudProject: account?.config["GCP_PROJECT"]?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? "",
                obstacle: reason
            )
        }
        return Item(
            id: package.id,
            name: WorkspaceActiveCapabilities.displayName(package.name),
            symbolName: package.icon,
            detail: CapabilityGuide.guide(for: package)?.summary
                ?? package.description.trimmingCharacters(in: .whitespacesAndNewlines),
            source: .package(takesConnections: !package.connectors.isEmpty),
            // A connection the workspace also turned on by itself reaches a
            // task with its capability off.
            isOn: isOn || connections.contains(where: \.isOn),
            obstacle: obstacle ?? (awaitsUpdate ? .awaitsUpdate : given.stopped.contains(package.id) ? .stopped : nil),
            connections: connections,
            includes: CapabilityPackageResourceSummary(package: package).contentSummary(separator: ", ")
        )
    }

    /// The packages this workspace has an activation for and that no list of
    /// active capabilities names: what is off, what left the library, and what
    /// a policy hides.
    private static func unlistedPackages(
        in workspace: Workspace, packages: [PluginPackage], listed: Set<String>, policy: CapabilityCatalogPolicyContext,
        given: Given
    ) -> [Item] {
        let definitions = Dictionary(
            (packages + PluginCatalog.builtInPackages).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first }
        )
        let enabled = Set(WorkspaceCapabilityActivation.enabledPluginIDs(of: workspace))
        let installed = WorkspaceCapabilityActivation.state(of: workspace).pluginIDs
        return Set(installed).union(enabled).subtracting(listed).compactMap { id in
            let isOn = enabled.contains(id)
            guard let package = definitions[id] else {
                // One that is off and gone has nothing left to turn on.
                return isOn ? Item(
                    id: id, name: id, symbolName: "puzzlepiece.extension", detail: "",
                    source: .package(takesConnections: false), isOn: true, obstacle: .missing
                ) : nil
            }
            let isVisible = CapabilityCatalogPolicy.decision(for: package, context: policy).isVisible
            guard isOn || isVisible else { return nil }
            return packageItem(
                package, isOn: isOn, obstacle: isVisible ? nil : .hidden, workspace: workspace, given: given
            )
        }
    }

    // MARK: What a person made

    /// A skill row appears in the inventory as a package with this ID.
    private static func ownSkillID(_ package: PluginPackage) -> UUID? {
        guard package.id.hasPrefix("skill."),
              ["workspace", "shared"].contains(package.sourceMetadata?.kind ?? "") else { return nil }
        return UUID(uuidString: String(package.id.dropFirst("skill.".count)))
    }

    private static func ownSkill(_ package: PluginPackage, id: UUID, isOn: Bool) -> Item {
        Item(
            id: ownID(.skill, id),
            name: WorkspaceActiveCapabilities.displayName(package.name),
            symbolName: package.icon,
            detail: package.description.trimmingCharacters(in: .whitespacesAndNewlines),
            source: .own(.skill, id, isShared: package.sourceMetadata?.kind == "shared"),
            isOn: isOn,
            includes: CapabilityPackageResourceSummary(package: package).contentSummary(separator: ", ")
        )
    }

    /// The connections and tools that no row above holds, and the shared ones
    /// that are off here.
    private static func ownRows(
        capabilities: WorkspaceCapabilities, listed: [Item], packages: [PluginPackage]
    ) -> [Item] {
        let bound = Set(listed.flatMap { $0.connections.map(\.id) })
            .union(WorkspaceCapabilityActivation.bindingOnlyAccountIDs(of: capabilities.workspace))
        let projected = Set(capabilities.projection.tools.map(\.id))
        let projectedSkills = Set(capabilities.projection.skills.map(\.id))
        // What belongs to a skill comes and goes with it, and its row says so.
        let skills = Set(listed.compactMap { item -> UUID? in
            if case .own(.skill, let id, _) = item.source, item.isOn { return id }
            return nil
        })
        let overriding = WorkspaceCapabilityActivation.overridingRowIDs(of: capabilities.workspace)
        func isFree(_ skill: Skill?) -> Bool { skill.map { !skills.contains($0.id) } ?? true }

        let activeConnectors = capabilities.activeConnectors.filter { !bound.contains($0.id) && isFree($0.skill) }
        let activeTools = capabilities.activeTools.filter { !projected.contains($0.id) && isFree($0.skill) }
        let activeIDs = Set(capabilities.activeConnectors.map(\.id)).union(capabilities.activeTools.map(\.id))
        let listedIDs = Set(listed.map(\.id))
        let packageIDs = Set(packages.map(\.id))

        // A skill of a capability that is off here stays on for tasks when the
        // workspace has it as its own row.
        let represented = Set(listed.filter(\.isOn).map(\.id))
        let activeSkills = capabilities.activeSkills.filter {
            !$0.isHiddenFromCapabilityLists && !projectedSkills.contains($0.id)
                && !listedIDs.contains(ownID(.skill, $0.id)) && !represented.contains($0.originPackageID ?? "")
        }
        let activeSkillIDs = Set(activeSkills.map(\.id))

        var items = activeConnectors.map { own($0, isOn: true) } + activeTools.map { own($0, isOn: true) }
        items += activeSkills.map { own($0, isOn: true) }
        items += capabilities.availableGlobalSkills
            .filter {
                !listedIDs.contains(ownID(.skill, $0.id)) && !overriding.contains($0.id)
                    && !activeSkillIDs.contains($0.id) && !$0.isHiddenFromCapabilityLists
                    && !packageIDs.contains($0.originPackageID ?? "")
            }
            .map { own($0, isOn: false) }
        items += capabilities.availableGlobalConnectors
            // One that a package made is offered under its capability.
            .filter { !activeIDs.contains($0.id) && !bound.contains($0.id) && $0.skill == nil
                && $0.accountBindings.isEmpty && !packageIDs.contains($0.originPackageID ?? "") }
            .map { own($0, isOn: false) }
        items += capabilities.availableGlobalTools
            .filter { !activeIDs.contains($0.id) && !overriding.contains($0.id) && $0.skill == nil }
            .map { own($0, isOn: false) }
        return items
    }

    private static func own(_ skill: Skill, isOn: Bool) -> Item {
        Item(
            id: ownID(.skill, skill.id),
            name: WorkspaceActiveCapabilities.displayName(skill.name),
            symbolName: skill.icon,
            detail: skill.skillDescription.trimmingCharacters(in: .whitespacesAndNewlines),
            source: .own(.skill, skill.id, isShared: skill.isGlobal),
            isOn: isOn,
            includes: "1 skill"
        )
    }

    private static func own(_ connector: Connector, isOn: Bool) -> Item {
        let name = connector.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let address = connector.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        return Item(
            id: ownID(.connector, connector.id),
            name: name.isEmpty ? "Untitled connection" : name,
            symbolName: connector.icon,
            detail: address.isEmpty
                ? connector.connectorDescription.trimmingCharacters(in: .whitespacesAndNewlines) : address,
            source: .own(.connector, connector.id, isShared: connector.isGlobal),
            isOn: isOn,
            obstacle: isOn
                ? CapabilityConnectionObstacle.of(connector, componentID: "", package: nil).map(Obstacle.connection) : nil,
            includes: "1 connection"
        )
    }

    private static func own(_ tool: LocalTool, isOn: Bool) -> Item {
        let name = tool.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let detail = tool.toolDescription.trimmingCharacters(in: .whitespacesAndNewlines)
        return Item(
            id: ownID(.tool, tool.id),
            name: name.isEmpty ? "Untitled tool" : name,
            symbolName: LocalTool.iconForType(tool.toolType),
            detail: detail.isEmpty ? tool.displayCommand : detail,
            source: .own(.tool, tool.id, isShared: tool.isGlobal),
            isOn: isOn,
            includes: tool.toolType == "mcp" ? "1 MCP server" : "1 tool"
        )
    }
}
