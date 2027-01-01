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
    /// refreshes the rows.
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

    init(
        workspace: Workspace,
        globalSkills: [Skill],
        globalConnectors: [Connector],
        globalTools: [LocalTool],
        packages: [PluginPackage],
        approvalRecords: [CapabilityApprovalRecord],
        packPolicy: PackResolvedPolicy = .empty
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

struct CapabilityRailWorkspaceResourceIndex {
    let enabledCapabilityIDs: Set<String>
    let enabledGlobalSkillIDs: Set<String>
    let enabledGlobalConnectorIDs: Set<String>
    let enabledGlobalToolIDs: Set<String>
    let workspaceSkillIDs: Set<UUID>
    let workspaceToolIDs: Set<UUID>
    /// Bound here and switched off: no task gets them, so they turn nothing on.
    let switchedOffConnectorIDs: Set<UUID>
    let workspaceSkills: [Skill]
    let availableGlobalSkills: [Skill]
    let workspaceConnectors: [Connector]
    let availableGlobalConnectors: [Connector]
    let workspaceTools: [LocalTool]
    let availableGlobalTools: [LocalTool]
    /// Whether each installed plugin is on, by plugin ID.
    let activations: [String: Bool]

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
        workspaceToolIDs = Set(workspaceTools.map(\.id))
        switchedOffConnectorIDs = ConnectionSwitch.offAccountIDs(in: workspace)
        activations = Dictionary(
            WorkspaceCapabilityActivation.activations(of: workspace).map { ($0.pluginID, $0.isEnabled) },
            uniquingKeysWith: { _, last in last }
        )
    }
}

/// Whether a package is on in a workspace. Its activation alone says so; a
/// package without one is on when a row of it is.
struct CapabilityRailPackageSnapshotState {
    let isEnabled: Bool

    init(package: PluginPackage, index: CapabilityRailWorkspaceResourceIndex) {
        isEnabled = index.activations[package.id] ?? Self.isPackageEnabled(package, index: index)
    }

    private static func isPackageEnabled(
        _ package: PluginPackage, index: CapabilityRailWorkspaceResourceIndex
    ) -> Bool {
        if index.enabledCapabilityIDs.contains(package.id) { return true }

        let connectors = directlyLinkedConnectors(for: package, index: index)
        let tools = directlyLinkedTools(for: package, index: index)
        let linkedSkills = directlyLinkedSkills(for: package, index: index)
            + connectors.compactMap(\.skill) + tools.compactMap(\.skill)
        if linkedSkills.contains(where: { isSkillEnabled($0, index: index) }) { return true }
        if isProjectedResourceCapability(package) { return false }

        let linkedConnectors = connectors
            + linkedSkills.flatMap(\.connectors).filter { !index.switchedOffConnectorIDs.contains($0.id) }
        // As `CapabilityPackageState.isEnabled`: a workspace's own
        // account outlives its plugin, so only a shared one counts.
        return linkedConnectors.filter(\.isGlobal).contains { index.enabledGlobalConnectorIDs.contains($0.id.uuidString) }
            || (tools + linkedSkills.flatMap(\.localTools)).contains { isToolEnabled($0, index: index) }
    }

    private static func directlyLinkedSkills(
        for package: PluginPackage,
        index: CapabilityRailWorkspaceResourceIndex
    ) -> [Skill] {
        let candidates = index.workspaceSkills + index.availableGlobalSkills
        let originMatches = candidates.filter {
            CapabilityResourceOrigin.isOwnedBy($0, packageID: package.id)
        }
        if !originMatches.isEmpty { return originMatches }

        let packageSkillNames = Set(
            package.skills.map { CapabilityRuntimeResourceMatcher.normalizedName($0.name) }
                + [CapabilityRuntimeResourceMatcher.normalizedName(package.name)]
        )
        return candidates.filter { skill in
            packageSkillNames.contains(CapabilityRuntimeResourceMatcher.normalizedName(skill.name))
        }
    }

    private static func directlyLinkedConnectors(
        for package: PluginPackage,
        index: CapabilityRailWorkspaceResourceIndex
    ) -> [Connector] {
        let candidates = index.workspaceConnectors + index.availableGlobalConnectors
        let originMatches = candidates.filter {
            CapabilityResourceOrigin.isOwnedBy($0, packageID: package.id)
        }
        if !originMatches.isEmpty { return originMatches }

        let packageConnectorSpecs = package.connectors
        guard !packageConnectorSpecs.isEmpty else { return [] }
        return candidates.filter { connector in
            packageConnectorSpecs.contains {
                CapabilityRuntimeResourceMatcher.connectorMatches($0, connector: connector)
            }
        }
    }

    private static func directlyLinkedTools(
        for package: PluginPackage,
        index: CapabilityRailWorkspaceResourceIndex
    ) -> [LocalTool] {
        let candidates = index.workspaceTools + index.availableGlobalTools
        let originMatches = candidates.filter {
            CapabilityResourceOrigin.isOwnedBy($0, packageID: package.id)
        }
        if !originMatches.isEmpty { return originMatches }

        let packageToolSpecs = package.localTools
        guard !packageToolSpecs.isEmpty else { return [] }
        return candidates.filter { tool in
            packageToolSpecs.contains {
                CapabilityRuntimeResourceMatcher.toolMatches($0, tool: tool)
            }
        }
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

    private static func isToolEnabled(_ tool: LocalTool, index: CapabilityRailWorkspaceResourceIndex) -> Bool {
        tool.isGlobal
            ? index.enabledGlobalToolIDs.contains(tool.id.uuidString)
            : index.workspaceToolIDs.contains(tool.id)
    }
}
