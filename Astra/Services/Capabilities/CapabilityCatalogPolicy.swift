import Foundation
import ASTRACore
import ASTRAModels

struct CapabilityCatalogPolicyContext: Equatable {
    var userRoleIDs: Set<String>
    var workspaceTags: Set<String>
    var isAdmin: Bool
    var currentAppVersion: SemanticVersion
    var installedPackageIDs: Set<String>
    var enabledPackageIDs: Set<String>
    var approvalRecords: [CapabilityApprovalRecord]
    var packPolicy: PackResolvedPolicy

    init(
        userRoleIDs: Set<String> = [],
        workspaceTags: Set<String> = [],
        isAdmin: Bool = false,
        currentAppVersion: SemanticVersion = SemanticVersion(string: AppBuildInfo.current.version) ?? SemanticVersion(0, 0, 0),
        installedPackageIDs: Set<String> = [],
        enabledPackageIDs: Set<String> = [],
        approvalRecords: [CapabilityApprovalRecord] = [],
        packPolicy: PackResolvedPolicy = .empty
    ) {
        self.userRoleIDs = Self.normalizedSet(userRoleIDs)
        self.workspaceTags = Self.normalizedSet(workspaceTags)
        self.isAdmin = isAdmin
        self.currentAppVersion = currentAppVersion
        self.installedPackageIDs = installedPackageIDs
        self.enabledPackageIDs = enabledPackageIDs
        self.approvalRecords = approvalRecords
        self.packPolicy = packPolicy
    }

    private static func normalizedSet(_ values: Set<String>) -> Set<String> {
        Set(values.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }.filter { !$0.isEmpty })
    }

    /// Policy context for the person using this ASTRA install. ASTRA is a
    /// single-user app today: the local user owns the machine and the
    /// approval store, so they are the admin of their own catalog. This is
    /// the ONLY place that assumption lives — a future multi-user or
    /// MDM-managed mode changes admin resolution here, not at call sites.
    /// Do not construct contexts with a literal `isAdmin: true` outside
    /// this factory (enforced by an architecture fitness test).
    static func currentUser(
        workspace: Workspace,
        currentAppVersion: SemanticVersion = SemanticVersion(string: AppBuildInfo.current.version) ?? SemanticVersion(0, 0, 0),
        approvalRecords: [CapabilityApprovalRecord],
        packPolicy: PackResolvedPolicy? = nil,
        packPolicyResolver: (Workspace) -> PackResolvedPolicy = { PackWorkspacePolicyProvider.resolvedPolicy(for: $0) }
    ) -> CapabilityCatalogPolicyContext {
        workspaceUser(
            workspace: workspace,
            isAdmin: true,
            currentAppVersion: currentAppVersion,
            approvalRecords: approvalRecords,
            packPolicy: packPolicy,
            packPolicyResolver: packPolicyResolver
        )
    }

    static func workspaceUser(
        workspace: Workspace,
        userRoleIDs: Set<String> = [],
        workspaceTags: Set<String> = [],
        isAdmin: Bool = false,
        currentAppVersion: SemanticVersion = SemanticVersion(string: AppBuildInfo.current.version) ?? SemanticVersion(0, 0, 0),
        approvalRecords: [CapabilityApprovalRecord] = [],
        packPolicy: PackResolvedPolicy? = nil,
        packPolicyResolver: (Workspace) -> PackResolvedPolicy = { PackWorkspacePolicyProvider.resolvedPolicy(for: $0) }
    ) -> CapabilityCatalogPolicyContext {
        CapabilityCatalogPolicyContext(
            userRoleIDs: userRoleIDs,
            workspaceTags: workspaceTags,
            isAdmin: isAdmin,
            currentAppVersion: currentAppVersion,
            installedPackageIDs: workspace.installedPluginIDSet,
            enabledPackageIDs: Set(workspace.enabledCapabilityIDs),
            approvalRecords: approvalRecords,
            packPolicy: packPolicy ?? packPolicyResolver(workspace)
        )
    }
}

enum CapabilityCatalogBlocker: Equatable {
    case blockedApprovalStatus
    case draftRequiresApproval
    case adminApprovalRequired
    case hiddenFromUser
    case adminOnly
    case missingRole([String])
    case missingWorkspaceTag([String])
    case deprecatedForNewEnablement
    case appTooOld(required: String, current: String)
    case missingDependency(String)
    case conflictsWith(String)
    case approvalDigestMismatch
    case packPolicyRestricted(String)
    case packPolicyReviewRequired(String)
    case unsafeLocalTool(name: String, reason: String)
    case unsafeConnector(name: String, reason: String)
    case unsafeMCPServer(name: String, reason: String)

    var message: String {
        switch self {
        case .blockedApprovalStatus:
            return "Capability is blocked by catalog policy."
        case .draftRequiresApproval:
            return "Capability is still in draft review and requires approval."
        case .adminApprovalRequired:
            return "Capability requires admin approval."
        case .hiddenFromUser:
            return "Capability is hidden from this user."
        case .adminOnly:
            return "Capability is available to admins only."
        case .missingRole(let roles):
            return "Capability requires one of these roles: \(roles.joined(separator: ", "))."
        case .missingWorkspaceTag(let tags):
            return "Capability requires one of these workspace tags: \(tags.joined(separator: ", "))."
        case .deprecatedForNewEnablement:
            return "Capability is deprecated and cannot be newly enabled."
        case .appTooOld(let required, let current):
            return "Capability requires ASTRA \(required) or newer. Current version is \(current)."
        case .missingDependency(let dependency):
            return "Capability requires \(dependency) to be installed or enabled first."
        case .conflictsWith(let conflict):
            return "Capability conflicts with \(conflict)."
        case .approvalDigestMismatch:
            return "Capability contents changed after approval and require review again."
        case .packPolicyRestricted(let message):
            return message
        case .packPolicyReviewRequired(let message):
            return message
        case .unsafeLocalTool(let name, let reason):
            return "Local tool \(name) is unsafe: \(reason)."
        case .unsafeConnector(let name, let reason):
            return "Connector \(name) is unsafe: \(reason)."
        case .unsafeMCPServer(let name, let reason):
            return "MCP server \(name) is unsafe: \(reason)."
        }
    }
}

enum CapabilityCatalogWarning: Equatable {
    case deprecated
    case highRisk(CapabilityRiskLevel)
    case explicitUserConsentRequired
    case packPolicyWarning(String)

    var message: String {
        switch self {
        case .deprecated:
            return "Capability is deprecated. Existing use may continue, but new enablement is discouraged."
        case .highRisk(let risk):
            return "Capability is marked \(risk.rawValue) risk."
        case .explicitUserConsentRequired:
            return "Capability requires explicit user consent before use."
        case .packPolicyWarning(let message):
            return message
        }
    }
}

struct CapabilityCatalogDecision: Equatable {
    var governance: CapabilityGovernance
    var isVisible: Bool
    var canInstall: Bool
    var canEnable: Bool
    var canRun: Bool
    var requiresApproval: Bool
    var blockers: [CapabilityCatalogBlocker]
    var warnings: [CapabilityCatalogWarning]
    var policyEvidence: [PackPolicyEvidence]

    var blockerMessages: [String] {
        blockers.map(\.message)
    }

    /// Blockers that prevent enablement for reasons other than pending review.
    /// Draft / admin-approval / digest-mismatch gating is surfaced as
    /// "Needs attention" (an actionable approval step), so it must not be
    /// treated as a hard block. Any remaining blocker (explicitly blocked
    /// status, visibility scoping, unsafe tooling, version conflicts, etc.)
    /// genuinely prevents the user from acting and belongs in "Blocked".
    var hasNonApprovalBlockers: Bool {
        !nonApprovalBlockers.isEmpty
    }

    /// A draft, or changed after approval, whatever else blocks it.
    var awaitsApproval: Bool {
        blockers.contains(.draftRequiresApproval) || blockers.contains(.approvalDigestMismatch)
    }

    /// True when a review is all that stands between the package and a run:
    /// it is a draft, or its contents changed after approval. `adminOnly` is
    /// part of the draft baseline and goes away with the approval. A launch
    /// leaves such a package out and goes on; every other reason still stops it.
    /// A pack that hides or disables the package leaves it out as well, so the
    /// two together stop nothing either.
    var awaitsApprovalOnly: Bool {
        guard awaitsApproval else { return false }
        // A pack's own review gate is another review, and still stops the run.
        return blockers.allSatisfy {
            switch $0 {
            case .draftRequiresApproval, .adminApprovalRequired, .approvalDigestMismatch, .adminOnly, .packPolicyRestricted: true
            default: false
            }
        }
    }

    /// The blockers `hasNonApprovalBlockers` counts, in order.
    var nonApprovalBlockers: [CapabilityCatalogBlocker] {
        blockers.filter { blocker in
            switch blocker {
            case .draftRequiresApproval, .adminApprovalRequired, .approvalDigestMismatch, .packPolicyReviewRequired:
                return false
            default:
                return true
            }
        }
    }
}

enum CapabilityCatalogPolicy {
    static func decision(
        for package: PluginPackage,
        context: CapabilityCatalogPolicyContext
    ) -> CapabilityCatalogDecision {
        let approvalEvaluation = effectiveGovernance(for: package, context: context)
        let governance = approvalEvaluation.governance
        let isEnabled = context.enabledPackageIDs.contains(package.id)
        var visibilityBlockers: [CapabilityCatalogBlocker] = []
        var operationalBlockers = approvalEvaluation.blockers
        var warnings: [CapabilityCatalogWarning] = []
        var policyEvidence: [PackPolicyEvidence] = [PackResolvedPolicy.coreFloorEvidence]

        if governance.approvalStatus == .blocked {
            operationalBlockers.append(.blockedApprovalStatus)
            if !context.isAdmin {
                visibilityBlockers.append(.hiddenFromUser)
            }
        }

        switch governance.visibility {
        case .everyone:
            break
        case .hidden:
            visibilityBlockers.append(.hiddenFromUser)
        case .adminOnly:
            if !context.isAdmin {
                visibilityBlockers.append(.adminOnly)
            }
        case .roleScoped:
            let required = normalizedArray(governance.allowedRoles)
            if !context.isAdmin && !required.isEmpty && context.userRoleIDs.isDisjoint(with: Set(required)) {
                visibilityBlockers.append(.missingRole(required))
            }
        case .workspaceScoped:
            let required = normalizedArray(governance.allowedWorkspaceTags)
            if !context.isAdmin && !required.isEmpty && context.workspaceTags.isDisjoint(with: Set(required)) {
                visibilityBlockers.append(.missingWorkspaceTag(required))
            }
        }

        if governance.approvalStatus == .draft {
            operationalBlockers.append(.draftRequiresApproval)
        }

        if governance.requiresAdminApproval && !context.isAdmin {
            operationalBlockers.append(.adminApprovalRequired)
        }

        if governance.approvalStatus == .deprecated {
            warnings.append(.deprecated)
            if !isEnabled {
                operationalBlockers.append(.deprecatedForNewEnablement)
            }
        }

        if governance.riskLevel >= .high {
            warnings.append(.highRisk(governance.riskLevel))
        }
        if governance.requiresExplicitUserConsent {
            warnings.append(.explicitUserConsentRequired)
        }

        for blocker in package.installBlockers(
            appVersion: context.currentAppVersion,
            installedPluginIDs: context.installedPackageIDs.union(context.enabledPackageIDs)
        ) {
            switch blocker {
            case .appTooOld(let required, let current):
                operationalBlockers.append(.appTooOld(required: required, current: current))
            case .missingDependency(let dependency):
                operationalBlockers.append(.missingDependency(dependency))
            case .conflictsWith(let conflict):
                operationalBlockers.append(.conflictsWith(conflict))
            }
        }

        for tool in package.localTools {
            if let reason = LocalToolSecurityPolicy.unsafeInvocationReason(command: tool.command, arguments: tool.arguments) {
                operationalBlockers.append(.unsafeLocalTool(name: displayName(tool.name, fallback: tool.command), reason: reason))
            }
        }

        for connector in package.connectors {
            if let reason = PluginConnectorFieldTrust.credentialTransportViolation(of: connector, in: package) {
                operationalBlockers.append(.unsafeConnector(name: displayName(connector.name, fallback: connector.serviceType), reason: reason))
            }
        }

        for server in package.mcpServers {
            if let reason = unsafeMCPServerReason(server) {
                operationalBlockers.append(.unsafeMCPServer(name: displayName(server.displayName, fallback: server.id), reason: reason))
            }
            if let reason = unsafeMCPControlPlaneReason(server) {
                operationalBlockers.append(.unsafeMCPServer(
                    name: displayName(server.displayName, fallback: server.id),
                    reason: "unsafe MCP control-plane metadata: \(reason)"
                ))
            }
            if server.url != nil,
               let reason = RemoteMCPGatewayEndpointTrustPolicy.credentialForwardingEndpointViolation(
                   package: package,
                   server: server
               ) {
                operationalBlockers.append(.unsafeMCPServer(
                    name: displayName(server.displayName, fallback: server.id),
                    reason: reason
                ))
            }
            if let nameReason = MCPEnvironmentKeyPolicy.invalidNameReason(server: server) {
                operationalBlockers.append(.unsafeMCPServer(
                    name: displayName(server.displayName, fallback: server.id),
                    reason: nameReason
                ))
            }
            let undeclared = MCPEnvironmentKeyPolicy.undeclaredKeys(server: server, package: package)
            if !undeclared.isEmpty {
                operationalBlockers.append(.unsafeMCPServer(
                    name: displayName(server.displayName, fallback: server.id),
                    reason: "requests environment keys the package does not declare (\(undeclared.joined(separator: ", ")))"
                ))
            }
        }

        let packPolicy = context.packPolicy
        if packPolicy.hasUnresolvedEnabledPacks {
            let evidence = packPolicy.unresolvedEnabledPackEvidence
            operationalBlockers.append(.packPolicyRestricted(packPolicyMessage(from: evidence)))
            appendUniqueEvidence(evidence, to: &policyEvidence)
        }
        let hiddenEvidence = packPolicy.hiddenEvidence(for: package)
        if !hiddenEvidence.isEmpty {
            visibilityBlockers.append(.packPolicyRestricted(packPolicyMessage(from: hiddenEvidence)))
            appendUniqueEvidence(hiddenEvidence, to: &policyEvidence)
        }
        let disabledEvidence = packPolicy.disabledEvidence(for: package)
        if !disabledEvidence.isEmpty {
            operationalBlockers.append(.packPolicyRestricted(packPolicyMessage(from: disabledEvidence)))
            appendUniqueEvidence(disabledEvidence, to: &policyEvidence)
        }
        let reviewEvidence = packPolicy.reviewGateEvidence(for: package)
        if !reviewEvidence.isEmpty {
            appendUniqueEvidence(reviewEvidence, to: &policyEvidence)
            if !hasApprovedReviewRecord(for: package, context: context) {
                operationalBlockers.append(.packPolicyReviewRequired(packPolicyMessage(from: reviewEvidence)))
            }
        }
        let warningEvidence = packPolicy.warningEvidence(for: package)
        for evidence in warningEvidence {
            warnings.append(.packPolicyWarning(evidence.message))
        }
        appendUniqueEvidence(warningEvidence, to: &policyEvidence)

        let isVisible = visibilityBlockers.isEmpty
        let blockers = uniqueBlockers(visibilityBlockers + operationalBlockers)
        let canInstall = isVisible && blockers.isEmpty
        let canEnable = canInstall
        let runtimeBlockers = operationalBlockers.filter {
            if case .deprecatedForNewEnablement = $0 {
                return false
            }
            return true
        }
        let canRun = isVisible && isEnabled && runtimeBlockers.isEmpty
        let requiresApproval = governance.approvalStatus == .draft
            || governance.requiresAdminApproval
            || operationalBlockers.contains(.draftRequiresApproval)
            || operationalBlockers.contains(.adminApprovalRequired)
            || operationalBlockers.contains(.approvalDigestMismatch)
            || operationalBlockers.contains { blocker in
                if case .packPolicyReviewRequired = blocker { return true }
                return false
            }

        return CapabilityCatalogDecision(
            governance: governance,
            isVisible: isVisible,
            canInstall: canInstall,
            canEnable: canEnable,
            canRun: canRun,
            requiresApproval: requiresApproval,
            blockers: blockers,
            warnings: uniqueWarnings(warnings),
            policyEvidence: policyEvidence
        )
    }

    /// Which approval record governs `package`, the one rule for it: none
    /// when its version has no record (its own governance applies), a
    /// mismatch when its version has records but none for this copy's
    /// digest, else the newest record for this copy. The rows of a workspace
    /// are keyed on it (`CapabilityRailPackageSignature`), so a decision changes the key.
    enum ApprovalMatch: Equatable {
        case none
        case mismatch
        case record(CapabilityApprovalRecord)
    }

    static func approvalMatch(
        for package: PluginPackage,
        records: [CapabilityApprovalRecord],
        digest: (PluginPackage) -> String? = { try? CapabilityApprovalDigest.digest(for: $0) }
    ) -> ApprovalMatch {
        let versionRecords = records.filter { $0.packageID == package.id && $0.packageVersion == package.version }
        guard !versionRecords.isEmpty else { return .none }
        guard let digest = digest(package),
              let record = versionRecords.last(where: { $0.sourceDigest == digest }) else { return .mismatch }
        return .record(record)
    }

    private static func effectiveGovernance(
        for package: PluginPackage,
        context: CapabilityCatalogPolicyContext
    ) -> (governance: CapabilityGovernance, blockers: [CapabilityCatalogBlocker]) {
        var governance = package.governance
        var blockers: [CapabilityCatalogBlocker] = []
        let record: CapabilityApprovalRecord
        switch approvalMatch(for: package, records: context.approvalRecords) {
        case .none:
            return (governance, blockers)
        case .mismatch:
            blockers.append(.approvalDigestMismatch)
            return (governance, blockers)
        case .record(let matched):
            record = matched
        }

        governance.approvalStatus = record.status
        switch record.status {
        case .approved:
            governance.visibility = .everyone
            governance.requiresAdminApproval = false
            governance.requiresExplicitUserConsent = false
            governance.approvedBy = record.approvedBy
            governance.approvedAt = record.approvedAt
            governance.policyNotes = record.reviewNotes
        case .deprecated:
            governance.visibility = .everyone
            governance.requiresAdminApproval = false
            governance.approvedBy = record.approvedBy
            governance.approvedAt = record.approvedAt
            governance.policyNotes = record.reviewNotes
        case .blocked:
            governance.visibility = .everyone
            governance.requiresAdminApproval = true
            governance.approvedBy = record.approvedBy
            governance.approvedAt = record.approvedAt
            governance.policyNotes = record.reviewNotes
        case .draft:
            governance.requiresAdminApproval = true
        }
        return (governance, blockers)
    }

    private static func normalizedArray(_ values: [String]) -> [String] {
        values
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty }
            .sorted()
    }

    private static func displayName(_ value: String, fallback: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        return fallback.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func unsafeMCPServerReason(_ server: PluginMCPServer) -> String? {
        switch server.transport {
        case .stdio:
            let command = (server.command ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if let reason = LocalToolSecurityPolicy.unsafeInvocationReason(
                command: command,
                arguments: server.arguments.joined(separator: " ")
            ) {
                return reason
            }
        case .http, .sse:
            guard let url = server.url,
                  let scheme = url.scheme?.lowercased() else {
                return "remote MCP URL is missing or invalid"
            }
            if scheme == "https" {
                return nil
            }
            if scheme == "http", isLoopbackHost(url.host) {
                return nil
            }
            return "remote MCP URL must use HTTPS, except loopback HTTP for local development"
        }
        return nil
    }

    private static func unsafeMCPControlPlaneReason(_ server: PluginMCPServer) -> String? {
        guard let controlPlane = server.controlPlane else { return nil }
        let violations = controlPlane.invariantViolations()
        guard !violations.isEmpty else { return nil }
        return violations.map(\.shortDescription).joined(separator: "; ")
    }

    private static func isLoopbackHost(_ host: String?) -> Bool {
        guard let host = host?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !host.isEmpty else {
            return false
        }
        return host == "localhost"
            || host.hasSuffix(".localhost")
            || host == "127.0.0.1"
            || host == "::1"
    }

    private static func uniqueBlockers(_ blockers: [CapabilityCatalogBlocker]) -> [CapabilityCatalogBlocker] {
        var unique: [CapabilityCatalogBlocker] = []
        for blocker in blockers where !unique.contains(blocker) {
            unique.append(blocker)
        }
        return unique
    }

    private static func uniqueWarnings(_ warnings: [CapabilityCatalogWarning]) -> [CapabilityCatalogWarning] {
        var unique: [CapabilityCatalogWarning] = []
        for warning in warnings where !unique.contains(warning) {
            unique.append(warning)
        }
        return unique
    }

    private static func appendUniqueEvidence(
        _ evidence: [PackPolicyEvidence],
        to target: inout [PackPolicyEvidence]
    ) {
        for entry in evidence where !target.contains(entry) {
            target.append(entry)
        }
    }

    private static func packPolicyMessage(from evidence: [PackPolicyEvidence]) -> String {
        evidence.first?.message ?? "Capability is restricted by an enabled ASTRA pack policy."
    }

    private static func hasApprovedReviewRecord(
        for package: PluginPackage,
        context: CapabilityCatalogPolicyContext
    ) -> Bool {
        guard let digest = try? CapabilityApprovalDigest.digest(for: package) else {
            return false
        }
        return context.approvalRecords.contains {
            $0.packageID == package.id
                && $0.packageVersion == package.version
                && $0.sourceDigest == digest
                && $0.status == .approved
        }
    }
}
