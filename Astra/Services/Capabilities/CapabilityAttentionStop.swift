import Foundation
import ASTRACore
import ASTRAModels

/// What the launch checks write when they stop a run for a capability: which
/// one, and which of its connections. It is the payload of the
/// `runtime.launch_blocked` event, with the fields that event always has, so
/// who reads only those is not disturbed.
struct CapabilityStopPayload: Codable, Equatable, Sendable {
    struct Item: Codable, Equatable, Sendable {
        var packageID: String
        var packageName: String
        var need: CapabilityNeed
        /// `CapabilityProblem.repairID`: what has to be repaired.
        var repairID: String?
        var connectionID: UUID?
        var connectionName: String?
        /// Which key it was: the connection's `credentialNamespaceID`, its
        /// place in the Keychain. Each save of a key makes another one, and a
        /// new name, address or setting does not. It says nothing about the
        /// key itself. Nil for a connection from before there were places.
        var keySlot: UUID?
    }

    // The fields of `TaskRunLaunchBlockPayload` that are not optional.
    var kind = TaskRunLaunchBlockPayload.Kind.policyDiagnostic
    var title: String
    var message: String
    var missingCapabilities: [String]

    var capabilities: [Item]

    init(title: String, items: [Item]) {
        self.title = title
        message = title
        missingCapabilities = items.map(\.packageName).filter { !$0.isEmpty }
        capabilities = items
    }

    static func decode(from payload: String) -> CapabilityStopPayload? {
        try? JSONDecoder().decode(CapabilityStopPayload.self, from: Data(payload.utf8))
    }
}

/// The reasons that stop a task for a capability. The raw values are the ones
/// `TaskTurnRequest.terminalReason` and `TaskRun.stopReason` hold.
enum CapabilityStopReason: String, CaseIterable, Sendable {
    /// The run was at work when a sign-in ended.
    case sessionExpired = "capability_session_expired"
    case resourcesMissing = "capability_runtime_resources_missing"
    case connectionCheckFailed = "connector_preflight_failed"
    case programMissing = "mcp_server_executable_missing"
    /// A container does not get the sign-in of the Mac.
    case containerSignIn = "credential_projection_required"

    /// All but one stop the run before the message reaches the provider.
    var isBeforeLaunch: Bool { self != .sessionExpired }

    /// For a run that did not record more.
    var likelyNeed: CapabilityNeed { self == .sessionExpired ? .signIn : .setup }
}

/// A task that stopped because of a capability, and waits for the person.
struct CapabilityStop: Equatable, Sendable {
    let reason: CapabilityStopReason
    let runID: UUID?
    let date: Date
    let workspaceID: UUID?
    /// Empty for a run from before this was recorded.
    var items: [CapabilityStopPayload.Item] = []
    /// The sign-in that ended, as the run saw it.
    var repair: RepairAction?
    /// The run used an account of its own, which a sign-in on this Mac does not
    /// repair. Its own words say what to do.
    var needsManualSetup = false
    /// The few events of the run that explain the stop.
    var events: [TaskEventSnapshot] = []
    /// It was seen to work since the stop. The task still waits: only the
    /// person resumes it.
    var isRepaired = false
    /// The connection has another key than the one that stopped the run, and
    /// nobody knows yet whether its service takes it.
    var hasNewKey = false

    var need: CapabilityNeed { items.first?.need ?? reason.likelyNeed }

    /// What has to be repaired, when the run recorded it.
    var repairs: [String: CapabilityNeed] {
        var repairs: [String: CapabilityNeed] = [:]
        for item in items { if let id = item.repairID { repairs[id] = item.need } }
        if let repair, !needsManualSetup { repairs[CapabilityProblem.signInRepairID(repair, fallback: "")] = .signIn }
        return repairs
    }

    /// The state of the task in the bar, the lists and the header.
    var stateText: String { isRepaired || hasNewKey ? "Ready to resume" : need.stateText }

    /// The connection or the capability, when the run recorded it.
    var name: String? {
        let recorded = items.first.map { $0.connectionName ?? $0.packageName } ?? signInProblem?.name
        return recorded.flatMap { $0.isEmpty ? nil : $0 }
    }

    /// Why the task waits, in one line.
    var sentence: String {
        guard let name else { return "A capability of this task is not ready." }
        guard !isRepaired else { return "\(name) works again. Resume to continue." }
        guard !hasNewKey else { return "\(name) has a new key. Resume to try again." }
        return switch need {
        case .signIn: "\(name) needs you to sign in."
        case .key: "\(name) needs a new key."
        case .keyUnreadable: "ASTRA cannot read the key for \(name)."
        case .program: "\(name) needs a program that is not installed."
        case .access, .setup: "\(name) is not ready."
        }
    }

    /// The sign-in that ended while the run was at work.
    var signInProblem: CapabilityProblem? {
        guard reason == .sessionExpired, !needsManualSetup, let repair else { return nil }
        let name = repair.componentName.hasSuffix(" login")
            ? String(repair.componentName.dropLast(" login".count)) : repair.componentName
        var problem = CapabilityProblem(
            packageID: items.first?.packageID ?? "", capabilityName: name, need: .signIn,
            repairID: CapabilityProblem.signInRepairID(repair, fallback: ""))
        problem.repair = repair
        return problem
    }

    /// Nothing here can repair the other stops, or see that they are repaired.
    /// They keep the message and the buttons they have.
    var hasNotice: Bool {
        guard !needsManualSetup else { return false }
        switch reason {
        case .sessionExpired: return repair != nil
        case .resourcesMissing: return items.isEmpty || items.contains { $0.repairID != nil }
        case .connectionCheckFailed: return items.contains { $0.need == .key }
        case .programMissing, .containerSignIn: return false
        }
    }
}

// MARK: - Written by the launch checks

extension CapabilityStopPayload {
    /// A connection that did not pass its check before the run.
    static func connection(_ issue: ConnectorPreflightIssue, connectors: [Connector], workspace: Workspace?) -> Self {
        let connector = connectors.first { $0.id == issue.connectorID }
        let packageID = connector?.originPackageID
        let package = packageID.flatMap { id in
            CapabilityRuntimeResourceMatcher.packageDefinitions(for: workspace).first { $0.id == id }
        }
        let needsKey = saysKeyIsWrong(issue.message)
        return CapabilityStopPayload(
            title: "\(issue.connectorName) did not pass its check.",
            items: [Item(
                packageID: packageID ?? "",
                packageName: package?.name ?? issue.connectorName,
                need: needsKey ? .key : .setup,
                repairID: needsKey ? CapabilityProblem.keyRepairID(of: issue.connectorID) : nil,
                connectionID: issue.connectorID,
                connectionName: issue.connectorName,
                keySlot: connector?.credentialNamespaceID
            )]
        )
    }

    /// Only the words the checks use for a key that is missing or refused. A
    /// service that is down must not ask the person for a new key.
    static func saysKeyIsWrong(_ message: String) -> Bool {
        ["Jira rejected the credentials", "Missing Keychain value", "authentication failed", "HTTP 401"]
            .contains { message.localizedCaseInsensitiveContains($0) }
    }

    /// The capabilities that are not complete.
    static func resources(
        _ issues: [CapabilityRuntimeIntegrityIssue],
        packages: [PluginPackage],
        statuses: [String: HealthStatus],
        connectors: [Connector]
    ) -> Self {
        var items: [Item] = []
        for issue in issues {
            let package = packages.first { $0.id == issue.packageID }
            let item = item(for: issue, package: package, statuses: statuses, connectors: connectors)
            if !items.contains(item) { items.append(item) }
        }
        // What the person can repair comes first: it names the state of the task.
        let sorted = items.filter { $0.repairID != nil } + items.filter { $0.repairID == nil }
        let names = CapabilityAudit.compactNames(Array(Set(sorted.map(\.packageName))).sorted())
        return CapabilityStopPayload(title: "\(names) is not ready.", items: sorted)
    }

    private static func item(
        for issue: CapabilityRuntimeIntegrityIssue, package: PluginPackage?,
        statuses: [String: HealthStatus], connectors: [Connector]
    ) -> Item {
        var item = Item(packageID: issue.packageID, packageName: issue.packageName, need: .setup)
        guard let package, issue.resourceKind == .credential || issue.resourceKind == .executable else { return item }
        if let (prerequisite, component) = PluginManifestConverter.setupComponents(of: package)
            .first(where: { $0.prerequisite.displayName == issue.resourceName && statuses[$0.prerequisite.id]?.isUsable == false }) {
            // The launch check already decided that this is a failure.
            guard case .problem(let problem) = CapabilityAttentionRules.finding(
                for: prerequisite, component: component, status: statuses[prerequisite.id],
                package: package, folder: "", isOnline: true
            ) else { return item }
            item.need = problem.need
            // Access is about the folder of the run, which has its own check.
            item.repairID = problem.need == .access || problem.need == .setup ? nil : problem.repairID
            return item
        }
        guard issue.resourceKind == .credential,
              let connector = connectors.first(where: { $0.name == issue.resourceName }) else { return item }
        item.need = issue.message.contains("missing Keychain value") || !issue.message.contains("could not read")
            ? .key : .keyUnreadable
        item.connectionID = connector.id
        item.connectionName = connector.name
        item.keySlot = connector.credentialNamespaceID
        item.repairID = CapabilityProblem.keyRepairID(of: connector.id)
        return item
    }

    /// Programs of tool servers that are not installed.
    static func programs(_ issues: [MCPRuntimeProjection.PreflightIssue], packages: [PluginPackage]) -> Self {
        let items = issues.map { issue in
            let serverID = issue.serverID
            let package = packages.first { $0.mcpServers.contains { $0.id == serverID } }
            return Item(packageID: package?.id ?? "", packageName: package?.name ?? serverID, need: .program)
        }
        return CapabilityStopPayload(title: "A program that a tool needs is not installed.", items: items)
    }

    static let containerSignIn = CapabilityStopPayload(
        title: "The container does not have the sign-in this task needs.", items: [])
}

private extension MCPRuntimeProjection.PreflightIssue {
    var serverID: String {
        switch self {
        case .missingExecutable(let serverID, _), .missingExecutableWithInstallSource(let serverID, _, _): serverID
        }
    }
}
