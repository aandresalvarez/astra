import Foundation
import ASTRACore
import ASTRAModels
import ASTRAPersistence

/// One check of one workspace: what is on in it, as plain values, and what the
/// Mac and the Keychain say about that.
struct CapabilityAttentionProbe: Sendable {
    struct Connection: Equatable, Sendable {
        let account: PluginCredentialReadiness.Account
        /// As this workspace knows it.
        let name: String
        let required: [String]
        let isRefused: Bool
    }

    struct Item: Equatable, Sendable {
        let package: PluginPackage
        let connections: [Connection]
    }

    let workspaceID: UUID
    let folder: String
    let items: [Item]

    /// The definitions a workspace is read against. They come from disk, so
    /// this never runs on the main actor.
    struct Library: Sendable {
        let packages: [PluginPackage]
        let approvals: [CapabilityApprovalRecord]

        static func load() async -> Library {
            await Task.detached(priority: .utility) {
                Library(
                    packages: CapabilityRuntimeResourceMatcher.packageDefinitions(),
                    approvals: CapabilityApprovalStore().records()
                )
            }.value
        }
    }

    /// Reads the live rows. No disk, no Keychain, no process.
    ///
    /// - Parameter isRefused: whether the service refused the key that this
    ///   connection has now.
    @MainActor
    init?(workspace: Workspace, library: Library, isRefused: (Connector) -> Bool) {
        guard workspace.isLive else { return nil }
        workspaceID = workspace.id
        folder = workspace.primaryPath
        items = CapabilityRuntimeResourceMatcher.enabledPackages(
            for: workspace, in: library.packages, approvalRecords: library.approvals
        ).map { package in
            Item(package: package, connections: Self.connections(
                of: package, in: workspace, library: library, isRefused: isRefused))
        }
    }

    @MainActor
    private static func connections(
        of package: PluginPackage, in workspace: Workspace, library: Library, isRefused: (Connector) -> Bool
    ) -> [Connection] {
        guard !package.connectors.isEmpty,
              let activation = WorkspaceCapabilityActivation.activation(for: package.id, in: workspace) else { return [] }
        let bound = CapabilityPackageState.boundAccountIDs(of: activation)
        return PluginRuntimeProjection.project(
            workspace: workspace, packages: [package], definitions: library.packages
        ).connectors.compactMap { connector in
            // Stanford Outlook signs in inside its own window, and says so there.
            guard connector.isLive, connector.authMethod != "none",
                  !connector.isStanfordOutlookMail else { return nil }
            return Connection(
                account: PluginCredentialReadiness.Account(connector),
                name: WorkspaceCapabilityActivation.alias(of: connector, in: workspace),
                required: PluginRuntimeProjection.requiredCredentialKeys(
                    of: connector, package: package, boundAccountIDs: bound, definitions: library.packages),
                isRefused: isRefused(connector)
            )
        }
    }

    // MARK: The slow half

    struct Answer: Equatable, Sendable {
        var problems: [CapabilityProblem] = []
        /// What was seen to work, by `CapabilityProblem.repairID`. Something
        /// the check could not tell is in neither list.
        var working: Set<String> = []
        /// Connections whose keys are there, and that no service is known to
        /// refuse. That does not say that the service takes them.
        var workingKeys: [String: PluginCredentialReadiness.Account] = [:]
    }

    /// Asks the Mac and the Keychain, away from the main actor.
    ///
    /// - Parameter known: what the last check found. It stays where this one
    ///   gets no answer.
    func answer(
        known: [CapabilityProblem],
        cache: PreflightCache,
        store: SecretStore,
        isOnline: @escaping @Sendable () async -> Bool
    ) async -> Answer {
        let accounts = items.flatMap(\.connections).map(\.account)
        async let credentials = Task.detached(priority: .utility) {
            PluginCredentialReadiness.load(accounts, store: store)
        }.value

        var answer = Answer()
        var ofMac: [String: CapabilityProblem] = [:]
        // A sign-in works when each check of the account passed.
        var signIns: [String: Bool] = [:]
        for item in items where !item.package.prerequisites.isEmpty {
            let statuses = await CapabilityHealthService.prerequisiteStatuses(
                for: item.package, cache: cache, workingDirectory: folder)
            // Asked only when it matters: most checks pass.
            let isOnline = statuses.values.contains(where: \.asksForAccount) ? await isOnline() : true
            let components = PluginManifestConverter.setupComponents(of: item.package)
            for (prerequisite, component) in components {
                let isHealthy = if case .healthy = statuses[prerequisite.id] { true } else { false }
                if isHealthy { answer.working.insert(CapabilityProblem.programRepairID(of: prerequisite.binary)) }
                guard CapabilityAttentionRules.asksForAccount(prerequisite),
                      let signIn = RepairAction.from(component, status: .unauthenticated(detail: "")),
                      signIn.executionCommand != nil else { continue }
                let repairID = CapabilityProblem.signInRepairID(signIn, fallback: prerequisite.binary)
                signIns[repairID] = isHealthy && signIns[repairID] != false
            }
            let findings = components.map { prerequisite, component in
                (checkID: prerequisite.id, finding: CapabilityAttentionRules.finding(
                    for: prerequisite, component: component, status: statuses[prerequisite.id],
                    package: item.package, folder: folder, isOnline: isOnline))
            }
            ofMac[item.package.id] = CapabilityAttentionRules.problem(
                findings: findings,
                known: known.first { $0.packageID == item.package.id && $0.connectionID == nil }
            )
        }

        answer.working.formUnion(signIns.filter(\.value).keys)

        let readiness = await credentials
        for item in items {
            if let problem = ofMac[item.package.id] { answer.problems.append(problem) }
            for connection in item.connections {
                let id = connection.account.id
                guard let status = readiness.accounts[id] else { continue }
                if let found = CapabilityAttentionRules.keyNeed(
                    required: Set(connection.required), missing: status.missingKeys,
                    unreadable: status.unavailableKeys, isRefused: connection.isRefused
                ) {
                    answer.problems.append(.ofConnection(
                        id, name: connection.name, need: found.need, keys: found.keys, package: item.package))
                } else {
                    answer.workingKeys[CapabilityProblem.keyRepairID(of: id)] = connection.account
                }
            }
        }
        // Two capabilities can sign in with one command and check it in two ways.
        answer.working.subtract(answer.problems.map(\.repairID))
        return answer
    }
}

private extension HealthStatus {
    var asksForAccount: Bool {
        switch self {
        case .unauthenticated, .authorizationRequired: true
        case .healthy, .unverified, .unresponsive, .missingBinary, .notChecked: false
        }
    }
}
