import Foundation
import ASTRACore
import ASTRAModels

struct CapabilityRailSnapshotSignature: Hashable {
    let workspaceID: UUID
    let workspaceName: String
    let enabledCapabilityIDs: [String]
    let installedPluginIDs: [String]
    let installedPluginVersions: [String]
    /// Each activation's revision, so a settings, binding or override change
    /// refreshes the rail.
    let activationRevisions: [String]
    let enabledGlobalSkillIDs: [String]
    let enabledGlobalConnectorIDs: [String]
    let enabledGlobalToolIDs: [String]
    let workspaceSkills: [CapabilityRailResourceSignature]
    let workspaceConnectors: [CapabilityRailResourceSignature]
    let workspaceTools: [CapabilityRailResourceSignature]
    let globalSkills: [CapabilityRailResourceSignature]
    let globalConnectors: [CapabilityRailResourceSignature]
    let globalTools: [CapabilityRailResourceSignature]
    let packages: [CapabilityRailPackageSignature]
    let approvalRecords: [CapabilityRailApprovalSignature]
    let packPolicy: CapabilityRailPackPolicySignature
    let prerequisiteStatuses: [CapabilityRailPrerequisiteStatusSignature]

    init(
        workspace: Workspace,
        globalSkills: [Skill],
        globalConnectors: [Connector],
        globalTools: [LocalTool],
        packages: [PluginPackage],
        approvalRecords: [CapabilityApprovalRecord],
        packPolicy: PackResolvedPolicy = .empty,
        prerequisiteStatuses: [String: HealthStatus]
    ) {
        workspaceID = workspace.id
        workspaceName = workspace.name
        enabledCapabilityIDs = workspace.enabledCapabilityIDs.sorted()
        var installedPlugins: [(id: String, version: String)] = []
        for (index, id) in workspace.installedPluginIDs.enumerated() {
            let version = index < workspace.installedPluginVersions.count
                ? workspace.installedPluginVersions[index]
                : ""
            installedPlugins.append((id: id, version: version))
        }
        installedPlugins.sort { lhs, rhs in
            lhs.id == rhs.id ? lhs.version < rhs.version : lhs.id < rhs.id
        }
        installedPluginIDs = installedPlugins.map { $0.id }
        installedPluginVersions = installedPlugins.map { $0.version }
        activationRevisions = WorkspaceCapabilityActivation.activations(of: workspace)
            .map { "\($0.pluginID):\($0.isEnabled):\($0.revision)" }
            .sorted()
        enabledGlobalSkillIDs = workspace.enabledGlobalSkillIDs.sorted()
        enabledGlobalConnectorIDs = workspace.enabledGlobalConnectorIDs.sorted()
        enabledGlobalToolIDs = workspace.enabledGlobalToolIDs.sorted()
        workspaceSkills = workspace.skills.map(CapabilityRailResourceSignature.init(skill:)).sorted()
        workspaceConnectors = workspace.connectors.map(CapabilityRailResourceSignature.init(connector:)).sorted()
        workspaceTools = workspace.localTools.map(CapabilityRailResourceSignature.init(tool:)).sorted()
        self.globalSkills = globalSkills.map(CapabilityRailResourceSignature.init(skill:)).sorted()
        self.globalConnectors = globalConnectors.map(CapabilityRailResourceSignature.init(connector:)).sorted()
        self.globalTools = globalTools.map(CapabilityRailResourceSignature.init(tool:)).sorted()
        self.packages = packages.map { CapabilityRailPackageSignature(package: $0, approvalRecords: approvalRecords) }.sorted()
        self.approvalRecords = approvalRecords.map(CapabilityRailApprovalSignature.init(record:)).sorted()
        self.packPolicy = CapabilityRailPackPolicySignature(policy: packPolicy)
        self.prerequisiteStatuses = prerequisiteStatuses.map(CapabilityRailPrerequisiteStatusSignature.init(id:status:)).sorted()
    }
}

struct CapabilityRailResourceSignature: Hashable, Comparable {
    let id: UUID
    let kind: String
    let name: String
    let isGlobal: Bool
    let updatedAt: Date
    let relatedIDs: [UUID]
    let keySignature: [String]
    let originPackageID: String?
    let originPackageVersion: String?
    let originComponentID: String?

    init(skill: Skill) {
        id = skill.id
        kind = "skill"
        name = skill.name
        isGlobal = skill.isGlobal
        updatedAt = skill.updatedAt
        relatedIDs = (skill.connectors.map(\.id) + skill.localTools.map(\.id)).sorted { $0.uuidString < $1.uuidString }
        keySignature =
            CapabilityRailSignatureParts.list("allowedTools", skill.allowedTools) +
            CapabilityRailSignatureParts.list("disallowedTools", skill.disallowedTools) +
            CapabilityRailSignatureParts.list("customTools", skill.customTools) +
            CapabilityRailSignatureParts.list("environmentKeys", skill.environmentKeys)
        originPackageID = skill.originPackageID
        originPackageVersion = skill.originPackageVersion
        originComponentID = skill.originComponentID
    }

    init(connector: Connector) {
        id = connector.id
        kind = "connector"
        name = connector.name
        isGlobal = connector.isGlobal
        updatedAt = connector.updatedAt
        relatedIDs = connector.skill.map { [$0.id] } ?? []
        keySignature = [
            CapabilityRailSignatureParts.field("serviceType", connector.serviceType),
            CapabilityRailSignatureParts.field("authMethod", connector.authMethod)
        ] +
            CapabilityRailSignatureParts.list("credentialKeys", connector.credentialKeys) +
            CapabilityRailSignatureParts.list("configKeys", connector.configKeys)
        originPackageID = connector.originPackageID
        originPackageVersion = connector.originPackageVersion
        originComponentID = connector.originComponentID
    }

    init(tool: LocalTool) {
        id = tool.id
        kind = "tool"
        name = tool.name
        isGlobal = tool.isGlobal
        updatedAt = tool.updatedAt
        relatedIDs = tool.skill.map { [$0.id] } ?? []
        keySignature = [
            CapabilityRailSignatureParts.field("toolType", tool.toolType),
            CapabilityRailSignatureParts.field("command", tool.command),
            CapabilityRailSignatureParts.field("arguments", tool.arguments)
        ]
        originPackageID = tool.originPackageID
        originPackageVersion = tool.originPackageVersion
        originComponentID = tool.originComponentID
    }

    static func < (lhs: CapabilityRailResourceSignature, rhs: CapabilityRailResourceSignature) -> Bool {
        if lhs.kind != rhs.kind { return lhs.kind < rhs.kind }
        return lhs.id.uuidString < rhs.id.uuidString
    }
}

private enum CapabilityRailSignatureParts {
    static func field(_ name: String, _ value: String) -> String {
        "\(name)=\(value)"
    }

    static func list(_ name: String, _ values: [String]) -> [String] {
        values.sorted().map { "\(name)[]=\($0)" }
    }
}

struct CapabilityRailPackageSignature: Hashable, Comparable {
    let id: String
    let version: String
    let name: String
    let category: String
    let sourceKind: String?
    let governanceStatus: String
    let resourceCounts: [Int]
    let requirementNames: [String]
    /// What an activation accepts (`PluginDefinitionDigest`): a definition
    /// replaced under the same version changes whether one awaits Add.
    let contentDigest: String
    /// The approval record that governs this copy, by the policy's own rule
    /// (`CapabilityCatalogPolicy.approvalMatch`): a block, revocation or
    /// approval, or a copy whose digest no longer matches its record,
    /// changes it, though the package and the record list may not.
    let approval: String

    init(package: PluginPackage, approvalRecords: [CapabilityApprovalRecord] = []) {
        id = package.id
        version = package.version
        name = package.name
        category = package.category
        sourceKind = package.sourceMetadata?.kind
        governanceStatus = package.governance.approvalStatus.rawValue
        resourceCounts = CapabilityPackageResourceSummary(package: package).resourceCountsForCacheSignature
        requirementNames = package.prerequisites.map(\.displayName).sorted()
        contentDigest = PluginDefinitionDigest.content(of: package)
        switch CapabilityCatalogPolicy.approvalMatch(
            for: package, records: approvalRecords, digest: CapabilityApprovalDigest.memoizedDigest(for:)
        ) {
        case .none: approval = ""
        case .mismatch: approval = "mismatch"
        case .record(let record): approval = "\(record.id)|\(record.status.rawValue)|\(record.approvedAt.timeIntervalSinceReferenceDate)"
        }
    }

    static func < (lhs: CapabilityRailPackageSignature, rhs: CapabilityRailPackageSignature) -> Bool {
        lhs.id == rhs.id ? lhs.version < rhs.version : lhs.id < rhs.id
    }
}

struct CapabilityRailApprovalSignature: Hashable, Comparable {
    let id: String
    let status: String
    let approvedAt: Date

    init(record: CapabilityApprovalRecord) {
        id = record.id
        status = record.status.rawValue
        approvedAt = record.approvedAt
    }

    static func < (lhs: CapabilityRailApprovalSignature, rhs: CapabilityRailApprovalSignature) -> Bool {
        lhs.id == rhs.id ? lhs.approvedAt < rhs.approvedAt : lhs.id < rhs.id
    }
}

struct CapabilityRailPackPolicySignature: Hashable {
    let hiddenShelfIDs: [String]
    let hiddenCapabilityPackageIDs: [String]
    let hiddenCapabilityTags: [String]
    let disabledCapabilityPackageIDs: [String]
    let disabledCapabilityTags: [String]
    let hiddenRules: [CapabilityRailPackPolicyRuleSignature]
    let disabledRules: [CapabilityRailPackPolicyRuleSignature]
    let warningRules: [CapabilityRailPackPolicyRuleSignature]
    let reviewGateRules: [CapabilityRailPackPolicyRuleSignature]
    let explicitConsentRules: [CapabilityRailPackPolicyRuleSignature]
    let unresolvedEnabledPackIDs: [String]
    let diagnostics: [CapabilityRailPackPolicyDiagnosticSignature]

    init(policy: PackResolvedPolicy) {
        hiddenShelfIDs = policy.hiddenShelfIDs.map(\.rawValue).sorted()
        hiddenCapabilityPackageIDs = policy.hiddenCapabilityPackageIDs.sorted()
        hiddenCapabilityTags = policy.hiddenCapabilityTags.sorted()
        disabledCapabilityPackageIDs = policy.disabledCapabilityPackageIDs.sorted()
        disabledCapabilityTags = policy.disabledCapabilityTags.sorted()
        hiddenRules = policy.hiddenCapabilityRules.map(CapabilityRailPackPolicyRuleSignature.init(rule:)).sorted()
        disabledRules = policy.disabledCapabilityRules.map(CapabilityRailPackPolicyRuleSignature.init(rule:)).sorted()
        warningRules = policy.warningRules.map(CapabilityRailPackPolicyRuleSignature.init(rule:)).sorted()
        reviewGateRules = policy.reviewGateRules.map(CapabilityRailPackPolicyRuleSignature.init(rule:)).sorted()
        explicitConsentRules = policy.explicitConsentRules.map(CapabilityRailPackPolicyRuleSignature.init(rule:)).sorted()
        unresolvedEnabledPackIDs = policy.unresolvedEnabledPackIDs.sorted()
        diagnostics = policy.diagnostics.map(CapabilityRailPackPolicyDiagnosticSignature.init(diagnostic:)).sorted()
    }
}

struct CapabilityRailPackPolicyRuleSignature: Hashable, Comparable {
    let targetID: String?
    let targetTag: String?
    let targetMCPServerID: String?
    let targetMCPToolName: String?
    let evidence: CapabilityRailPackPolicyEvidenceSignature

    init(rule: PackPolicyRule) {
        targetID = rule.targetID
        targetTag = rule.targetTag
        targetMCPServerID = rule.targetMCPServerID
        targetMCPToolName = rule.targetMCPToolName
        evidence = CapabilityRailPackPolicyEvidenceSignature(evidence: rule.evidence)
    }

    static func < (lhs: CapabilityRailPackPolicyRuleSignature, rhs: CapabilityRailPackPolicyRuleSignature) -> Bool {
        [
            lhs.targetID ?? "",
            lhs.targetTag ?? "",
            lhs.targetMCPServerID ?? "",
            lhs.targetMCPToolName ?? "",
            lhs.evidence.sortKey
        ].joined(separator: "\u{1F}")
            < [
                rhs.targetID ?? "",
                rhs.targetTag ?? "",
                rhs.targetMCPServerID ?? "",
                rhs.targetMCPToolName ?? "",
                rhs.evidence.sortKey
            ].joined(separator: "\u{1F}")
    }
}

struct CapabilityRailPackPolicyEvidenceSignature: Hashable {
    let kind: String
    let packID: String?
    let restrictionID: String?
    let contributionKind: String
    let action: String
    let target: String
    let message: String

    var sortKey: String {
        [kind, packID ?? "", restrictionID ?? "", contributionKind, action, target, message].joined(separator: "\u{1F}")
    }

    init(evidence: PackPolicyEvidence) {
        kind = evidence.kind.rawValue
        packID = evidence.packID
        restrictionID = evidence.restrictionID
        contributionKind = evidence.contributionKind
        action = evidence.action
        target = evidence.target
        message = evidence.message
    }
}

struct CapabilityRailPackPolicyDiagnosticSignature: Hashable, Comparable {
    let code: String
    let packID: String?
    let restrictionID: String
    let message: String

    init(diagnostic: PackPolicyDiagnostic) {
        code = diagnostic.code.rawValue
        packID = diagnostic.packID
        restrictionID = diagnostic.restrictionID
        message = diagnostic.message
    }

    static func < (lhs: CapabilityRailPackPolicyDiagnosticSignature, rhs: CapabilityRailPackPolicyDiagnosticSignature) -> Bool {
        [lhs.code, lhs.packID ?? "", lhs.restrictionID, lhs.message].joined(separator: "\u{1F}")
            < [rhs.code, rhs.packID ?? "", rhs.restrictionID, rhs.message].joined(separator: "\u{1F}")
    }
}

struct CapabilityRailPrerequisiteStatusSignature: Hashable, Comparable {
    let id: String
    let status: String

    init(id: String, status: HealthStatus) {
        self.id = id
        self.status = Self.statusSignature(status)
    }

    static func < (lhs: CapabilityRailPrerequisiteStatusSignature, rhs: CapabilityRailPrerequisiteStatusSignature) -> Bool {
        lhs.id < rhs.id
    }

    private static func statusSignature(_ status: HealthStatus) -> String {
        switch status {
        case .healthy(let path, let version):
            "healthy:\(path):\(version)"
        case .unverified(let path, let detail):
            "unverified:\(path):\(detail)"
        case .unauthenticated(let detail):
            "unauthenticated:\(detail)"
        case .authorizationRequired(let detail, let authorizationURL):
            // Every associated value has to participate: a status that gains or loses its
            // authorization URL is a different status, and dropping it here would serve a
            // stale snapshot to any consumer that renders the Authorize affordance.
            "authorizationRequired:\(detail):\(authorizationURL?.absoluteString ?? "")"
        case .unresponsive(let detail):
            "unresponsive:\(detail)"
        case .missingBinary:
            "missingBinary"
        case .notChecked(let detail):
            "notChecked:\(detail)"
        }
    }
}

struct CapabilityRailSnapshotCache {
    private let capacity: Int
    private var snapshots: [CapabilityRailSnapshotSignature: CapabilityRailSnapshot] = [:]
    private var insertionOrder: [CapabilityRailSnapshotSignature] = []

    init(capacity: Int = 16) {
        self.capacity = max(1, capacity)
    }

    func matches(_ signature: CapabilityRailSnapshotSignature) -> Bool {
        snapshots[signature] != nil
    }

    func snapshot(for signature: CapabilityRailSnapshotSignature) -> CapabilityRailSnapshot? {
        snapshots[signature]
    }

    mutating func store(_ snapshot: CapabilityRailSnapshot, for signature: CapabilityRailSnapshotSignature) {
        if snapshots[signature] == nil {
            insertionOrder.append(signature)
        }
        snapshots[signature] = snapshot
        while insertionOrder.count > capacity, let oldest = insertionOrder.first {
            insertionOrder.removeFirst()
            snapshots.removeValue(forKey: oldest)
        }
    }
}

struct CapabilityRailWorkspaceResourceIndex {
    let enabledCapabilityIDs: Set<String>
    let enabledGlobalSkillIDs: Set<String>
    let enabledGlobalConnectorIDs: Set<String>
    let enabledGlobalToolIDs: Set<String>
    let workspaceSkillIDs: Set<UUID>
    let workspaceConnectorIDs: Set<UUID>
    let workspaceToolIDs: Set<UUID>
    let activeConnectorIDs: Set<UUID>
    /// Bound here and switched off: no task gets them, so no row counts them.
    let switchedOffConnectorIDs: Set<UUID>
    let workspaceSkills: [Skill]
    let availableGlobalSkills: [Skill]
    let workspaceConnectors: [Connector]
    let availableGlobalConnectors: [Connector]
    let workspaceTools: [LocalTool]
    let availableGlobalTools: [LocalTool]
    /// Installed plugins' activations: whether each is on and the rows it
    /// uses (projected skills and tools, bound accounts), by plugin ID.
    let activations: [String: CapabilityRailActivationResources]

    init(workspace: Workspace, capabilities: WorkspaceCapabilities) {
        enabledCapabilityIDs = Set(workspace.enabledCapabilityIDs)
        enabledGlobalSkillIDs = Set(workspace.enabledGlobalSkillIDs)
        enabledGlobalConnectorIDs = Set(workspace.enabledGlobalConnectorIDs)
        enabledGlobalToolIDs = Set(workspace.enabledGlobalToolIDs)
        workspaceSkills = capabilities.workspaceSkills
        availableGlobalSkills = capabilities.availableGlobalSkills
        workspaceConnectors = capabilities.workspaceConnectors
        availableGlobalConnectors = capabilities.availableGlobalConnectors
        workspaceTools = capabilities.workspaceTools
        availableGlobalTools = capabilities.availableGlobalTools
        workspaceSkillIDs = Set(workspaceSkills.map(\.id))
        workspaceConnectorIDs = Set(workspaceConnectors.map(\.id))
        workspaceToolIDs = Set(workspaceTools.map(\.id))
        activeConnectorIDs = Set(capabilities.activeConnectors.map(\.id))
        let switchedOff = ConnectionSwitch.offAccountIDs(in: workspace)
        switchedOffConnectorIDs = switchedOff
        let projection = capabilities.projection
        var activations: [String: CapabilityRailActivationResources] = [:]
        for activation in WorkspaceCapabilityActivation.activations(of: workspace) {
            // An override row has no plugin provenance: it belongs to the
            // activation that names it.
            let overrides = Set(activation.overridingRowIDs.compactMap(UUID.init(uuidString:)))
            activations[activation.pluginID] = CapabilityRailActivationResources(
                record: activation,
                isEnabled: activation.isEnabled,
                skills: projection.skills.filter { $0.originPackageID == activation.pluginID || overrides.contains($0.id) },
                tools: projection.tools.filter { $0.originPackageID == activation.pluginID || overrides.contains($0.id) },
                accounts: activation.bindings.filter { !$0.isDeleted }.compactMap(\.account).filter { !switchedOff.contains($0.id) },
                accountIDsByComponent: CapabilityPackageState.boundAccountIDs(of: activation)
            )
        }
        self.activations = activations
    }
}

struct CapabilityRailActivationResources {
    let record: PluginActivation
    let isEnabled: Bool
    let skills: [Skill]
    let tools: [LocalTool]
    let accounts: [Connector]
    /// The accounts by connector component, so each component is checked
    /// against its own (`CapabilityPackageState.connector(_:serves:boundAccountIDs:)`).
    let accountIDsByComponent: [String: Set<UUID>]
}

struct CapabilityRailPackageSnapshotState {
    let linkedSkills: [Skill]
    let linkedConnectors: [Connector]
    let linkedTools: [LocalTool]
    let isEnabled: Bool
    let readiness: CapabilityReadiness

    init(package: PluginPackage, index: CapabilityRailWorkspaceResourceIndex) {
        let activation = index.activations[package.id]
        let directSkills = activation?.skills ?? Self.directlyLinkedSkills(for: package, index: index)
        let directConnectors = activation.map { Self.uniqueConnectors($0.accounts) }
            ?? Self.directlyLinkedConnectors(for: package, index: index)
        let directTools = activation?.tools ?? Self.directlyLinkedTools(for: package, index: index)
        let resolvedLinkedSkills = Self.uniqueSkills(
            directSkills + directConnectors.compactMap(\.skill) + directTools.compactMap(\.skill)
        )
        let resolvedLinkedConnectors = Self.uniqueConnectors(
            directConnectors + resolvedLinkedSkills.flatMap(\.connectors).filter { !index.switchedOffConnectorIDs.contains($0.id) }
        )
        let resolvedLinkedTools = Self.uniqueTools(
            directTools + resolvedLinkedSkills.flatMap(\.localTools)
        )
        let resolvedIsEnabled = activation?.isEnabled ?? Self.isPackageEnabled(
            package,
            linkedSkills: resolvedLinkedSkills,
            linkedConnectors: resolvedLinkedConnectors,
            linkedTools: resolvedLinkedTools,
            index: index
        )
        let resolvedReadiness = Self.readiness(
            for: package,
            isEnabled: resolvedIsEnabled,
            linkedConnectors: resolvedLinkedConnectors,
            index: index
        )
        linkedSkills = resolvedLinkedSkills
        linkedConnectors = resolvedLinkedConnectors
        linkedTools = resolvedLinkedTools
        isEnabled = resolvedIsEnabled
        readiness = resolvedReadiness
    }

    private static func directlyLinkedSkills(
        for package: PluginPackage,
        index: CapabilityRailWorkspaceResourceIndex
    ) -> [Skill] {
        let candidates = index.workspaceSkills + index.availableGlobalSkills
        let originMatches = candidates.filter {
            CapabilityResourceOrigin.isOwnedBy($0, packageID: package.id)
        }
        if !originMatches.isEmpty {
            return uniqueSkills(originMatches)
        }

        let packageSkillNames = Set(
            package.skills.map { CapabilityRuntimeResourceMatcher.normalizedName($0.name) }
                + [CapabilityRuntimeResourceMatcher.normalizedName(package.name)]
        )
        return uniqueSkills(candidates.filter { skill in
            packageSkillNames.contains(CapabilityRuntimeResourceMatcher.normalizedName(skill.name))
        })
    }

    private static func directlyLinkedConnectors(
        for package: PluginPackage,
        index: CapabilityRailWorkspaceResourceIndex
    ) -> [Connector] {
        let candidates = index.workspaceConnectors + index.availableGlobalConnectors
        let originMatches = candidates.filter {
            CapabilityResourceOrigin.isOwnedBy($0, packageID: package.id)
        }
        if !originMatches.isEmpty {
            return uniqueConnectors(originMatches)
        }

        let packageConnectorSpecs = package.connectors
        guard !packageConnectorSpecs.isEmpty else { return [] }
        return uniqueConnectors(candidates.filter { connector in
            packageConnectorSpecs.contains {
                CapabilityRuntimeResourceMatcher.connectorMatches($0, connector: connector)
            }
        })
    }

    private static func directlyLinkedTools(
        for package: PluginPackage,
        index: CapabilityRailWorkspaceResourceIndex
    ) -> [LocalTool] {
        let candidates = index.workspaceTools + index.availableGlobalTools
        let originMatches = candidates.filter {
            CapabilityResourceOrigin.isOwnedBy($0, packageID: package.id)
        }
        if !originMatches.isEmpty {
            return uniqueTools(originMatches)
        }

        let packageToolSpecs = package.localTools
        guard !packageToolSpecs.isEmpty else { return [] }
        return uniqueTools(candidates.filter { tool in
            packageToolSpecs.contains {
                CapabilityRuntimeResourceMatcher.toolMatches($0, tool: tool)
            }
        })
    }

    private static func isPackageEnabled(
        _ package: PluginPackage,
        linkedSkills: [Skill],
        linkedConnectors: [Connector],
        linkedTools: [LocalTool],
        index: CapabilityRailWorkspaceResourceIndex
    ) -> Bool {
        if index.enabledCapabilityIDs.contains(package.id) {
            return true
        }

        if isProjectedResourceCapability(package) {
            return linkedSkills.contains { isSkillEnabled($0, index: index) }
        }

        return linkedSkills.contains { isSkillEnabled($0, index: index) }
            // As `CapabilityPackageState.isEnabled`: a workspace's own
            // account outlives its plugin, so only a shared one counts.
            || linkedConnectors.contains { $0.isGlobal && isConnectorEnabled($0, index: index) }
            || linkedTools.contains { isToolEnabled($0, index: index) }
    }

    private static func readiness(
        for package: PluginPackage,
        isEnabled: Bool,
        linkedConnectors: [Connector],
        index: CapabilityRailWorkspaceResourceIndex
    ) -> CapabilityReadiness {
        guard isEnabled else { return .inactive }
        // On, but awaiting Add of the installed definition: nothing of it
        // runs (`CapabilityPackageState.readiness`).
        if let activation = index.activations[package.id], activation.isEnabled,
           PluginRuntimeProjection.awaitsUpdate(activation.record, to: package) {
            return CapabilityReadiness(level: .needsAttention, messages: [PluginsSurfacePresentation.awaitsUpdateMessage])
        }
        let hasActivation = index.activations[package.id] != nil
        let activeLinkedConnectors = linkedConnectors.filter { connector in
            index.activeConnectorIDs.contains(connector.id)
                || (!hasActivation && isConnectorEnabled(connector, index: index))
        }
        let messages = missingPackageConnectorMessages(
            for: package,
            activeLinkedConnectors: activeLinkedConnectors,
            boundAccountIDs: index.activations[package.id]?.accountIDsByComponent,
            switchedOff: index.switchedOffConnectorIDs
        ) + activeLinkedConnectors.flatMap {
            readinessMessages(for: $0, package: package, boundAccountIDs: index.activations[package.id]?.accountIDsByComponent)
        }

        return messages.isEmpty
            ? .ready
            : CapabilityReadiness(level: .needsAttention, messages: messages)
    }

    private static func isProjectedResourceCapability(_ package: PluginPackage) -> Bool {
        guard package.id.hasPrefix("skill.") else { return false }
        let kind = package.sourceMetadata?.kind
        return kind == "workspace" || kind == "shared"
    }

    private static func isSkillEnabled(_ skill: Skill, index: CapabilityRailWorkspaceResourceIndex) -> Bool {
        skill.isGlobal
            ? index.enabledGlobalSkillIDs.contains(skill.id.uuidString)
            : index.workspaceSkillIDs.contains(skill.id)
    }

    private static func isConnectorEnabled(_ connector: Connector, index: CapabilityRailWorkspaceResourceIndex) -> Bool {
        connector.isGlobal
            ? index.enabledGlobalConnectorIDs.contains(connector.id.uuidString)
            : index.workspaceConnectorIDs.contains(connector.id)
    }

    private static func isToolEnabled(_ tool: LocalTool, index: CapabilityRailWorkspaceResourceIndex) -> Bool {
        tool.isGlobal
            ? index.enabledGlobalToolIDs.contains(tool.id.uuidString)
            : index.workspaceToolIDs.contains(tool.id)
    }

    private static func readinessMessages(for connector: Connector, package: PluginPackage, boundAccountIDs: [String: Set<UUID>]?) -> [String] {
        guard connector.authMethod != "none" else { return [] }
        let name = connector.name.isEmpty ? "Connector" : connector.name
        if connector.isStanfordOutlookMail {
            var messages: [String] = []
            if connector.outlookClientID.isEmpty {
                messages.append("\(name): missing Microsoft client ID")
            }
            if !connector.hasConfiguredOutlookTenantDomain {
                messages.append("\(name): missing tenant domain")
            }
            return messages
        }

        let required = PluginRuntimeProjection.requiredCredentialKeys(of: connector, package: package, boundAccountIDs: boundAccountIDs)
        if required.isEmpty { return ["\(name): no credentials configured"] }
        let requiredKeys = Set(required)
        let missingKeys = connector.missingCredentialKeys().filter { requiredKeys.contains($0) }
        if !missingKeys.isEmpty {
            return ["\(name): missing Keychain value: \(missingKeys.joined(separator: ", "))"]
        }

        return []
    }

    private static func missingPackageConnectorMessages(
        for package: PluginPackage,
        activeLinkedConnectors: [Connector],
        boundAccountIDs: [String: Set<UUID>]?,
        switchedOff: Set<UUID>
    ) -> [String] {
        package.connectors.compactMap { packageConnector in
            // Every account of it was switched off: that is a choice, not a gap.
            let bound = boundAccountIDs?[CapabilityResourceOrigin.componentID(for: packageConnector)] ?? []
            guard bound.isEmpty || !bound.isSubset(of: switchedOff) else { return nil }
            let hasActiveConnector = activeLinkedConnectors.contains { connector in
                CapabilityPackageState.connector(connector, serves: packageConnector, boundAccountIDs: boundAccountIDs)
            }
            guard !hasActiveConnector else { return nil }
            let name = packageConnector.name.trimmingCharacters(in: .whitespacesAndNewlines)
            return "\(name.isEmpty ? package.name : name): connector not active for this workspace"
        }
    }

    private static func uniqueSkills(_ skills: [Skill]) -> [Skill] {
        var seen = Set<UUID>()
        return skills
            .filter { seen.insert($0.id).inserted }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    private static func uniqueConnectors(_ connectors: [Connector]) -> [Connector] {
        var seen = Set<UUID>()
        return connectors
            .filter { seen.insert($0.id).inserted }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    private static func uniqueTools(_ tools: [LocalTool]) -> [LocalTool] {
        var seen = Set<UUID>()
        return tools
            .filter { seen.insert($0.id).inserted }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }
}
