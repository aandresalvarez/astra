import Foundation
import SwiftData
import Testing
import ASTRACore
import ASTRAModels
@testable import ASTRAPersistence
@testable import ASTRA

/// A connection that is off in a workspace reaches no task there.
@MainActor
@Suite("A switched-off connection reaches no task", .serialized)
struct ConnectionSwitchAccessTests {
    private typealias Fixture = CapabilityConnectionFixture
    private static var retained: [ModelContainer] = []

    @Test("Off: not in the resolver, the environment, the workspace's list or a sent request. The other stays")
    func offIsOffEverywhere() throws {
        try Fixture.run { env in
            let first = try env.add("First"), second = try env.add("Second")
            let task = try env.addTask()
            try #require(env.accounts(of: task) == [first, second])

            try env.turn(second, on: false)

            #expect(env.accounts(of: task) == [first])
            #expect(WorkspaceCapabilities(workspace: env.workspace, packageDefinitions: [env.package]).activeConnectors.map(\.id) == [first])
            let environment = TaskCapabilityResolver(task: task).resolver.resolvedEnvironmentVariables
            #expect(!environment.values.contains { $0.contains("second") })
            #expect(environment.values.contains { $0.contains("first") })
            #expect(try env.acceptedAccounts(of: task) == [first])
        }
    }

    @Test("On again, it has the name, the place as default and the projects it had")
    func onAgainKeepsItsSettings() throws {
        try Fixture.run(shipped: true) { env in
            let first = try env.add("First"), second = try env.add("Second", projects: "ALL")
            try env.service.makeDefaultConnection(second, of: env.package, in: env.workspace, modelContext: env.context)
            try env.service.setWorkspaceSettings(.init(projects: "OPS"), of: second, package: env.package, in: env.workspace, modelContext: env.context)

            try env.turn(second, on: false)
            let off = env.service.connections(of: env.package, in: env.workspace)
            #expect(off.first { $0.id == second }?.isOn == false)
            // A default that is off answers for nothing: the other one does.
            #expect(off.first { $0.id == first }?.isDefault == true)

            try env.turn(second, on: true)
            let here = try #require(env.service.connections(of: env.package, in: env.workspace).first { $0.id == second })
            #expect(here.isOn && here.isDefault)
            #expect(here.projects == "OPS" && here.ownProjects == "ALL")
            #expect(env.accounts(of: try env.addTask()) == [first, second])
        }
    }

    @Test("The last one off turns the capability off, and only that one comes back")
    func lastOneOffTurnsTheCapabilityOff() throws {
        try Fixture.run { env in
            let first = try env.add("First"), second = try env.add("Second")
            let task = try env.addTask()
            try env.turn(first, on: false)
            try env.turn(second, on: false)
            #expect(env.activation()?.isEnabled == false)
            #expect(env.accounts(of: task).isEmpty)

            try env.turn(second, on: true)
            #expect(env.activation()?.isEnabled == true)
            #expect(env.accounts(of: task) == [second])
        }
    }

    @Test("Turning one on in a capability that was turned off as a whole turns on only that one")
    func oneOfACapabilityThatIsOff() throws {
        try Fixture.run { env in
            let first = try env.add("First"), second = try env.add("Second")
            try env.service.setCapability(env.package, on: false, in: env.workspace, modelContext: env.context)
            let task = try env.addTask()
            try #require(env.accounts(of: task).isEmpty)
            try env.turn(first, on: true)
            #expect(env.accounts(of: task) == [first])
            #expect(ConnectionSwitch.isOff(second, in: env.workspace))
        }
    }

    @Test("Off also takes a shared connection off the workspace's own list")
    func offTakesItOffTheSharedList() throws {
        try Fixture.run { env in
            let first = try env.add("First"), second = try env.add("Second")
            let account = try env.account(second)
            CapabilitySharing.promoteToShared(account, in: env.workspace)
            CapabilitySharing.enableShared(account, in: env.workspace)
            try env.context.save()
            try #require(WorkspaceCapabilityActivation.state(of: env.workspace).globalConnectorIDs.contains(second.uuidString))
            let task = try env.addTask()
            try env.turn(second, on: false)
            #expect(!WorkspaceCapabilityActivation.state(of: env.workspace).globalConnectorIDs.contains(second.uuidString))
            #expect(env.accounts(of: task) == [first])
        }
    }

    @Test("Off here says nothing about another workspace")
    func offIsForOneWorkspace() throws {
        try Fixture.run { env in
            let first = try env.add("First"), second = try env.add("Second")
            let other = try env.addWorkspace("Other")
            try env.turn(second, on: true, in: other)
            try env.turn(second, on: false)
            #expect(env.accounts(of: try env.addTask()) == [first])
            #expect(env.accounts(of: try env.addTask(in: other)) == [second])
        }
    }

    @Test("Removing the capability keeps an off connection away from tasks")
    func removeKeepsItOff() throws {
        try Fixture.run { env in
            _ = try env.add("First")
            let second = try env.add("Second")
            try env.turn(second, on: false)
            let task = try env.addTask()
            _ = try env.service.remove(env.package, modelContext: env.context)
            #expect(!env.accounts(of: task).contains(second))
        }
    }

    @Test("An Update that renames or drops the connector does not turn it on")
    func updateKeepsItOff() throws {
        try Fixture.run { env in
            let first = try env.add("First"), second = try env.add("Second")
            try env.turn(second, on: false)
            let task = try env.addTask()

            var renamed = env.package
            renamed.version = "2.0.0"
            renamed.connectors[0].id = "issues-v2"
            renamed.connectors[0].replaces = [env.component]
            try PluginUpdateService.reconcileAll(modelContext: env.context, packages: [renamed], mode: .release,
                approvalRecords: PluginOperationsTests.approvals([renamed]))
            CapabilityResolutionInputs.$pinned.withValue(CapabilityResolutionTestSupport.inputs(packages: [renamed])) {
                #expect(env.accounts(of: task) == [first])
            }

            var dropped = renamed
            dropped.version = "3.0.0"
            dropped.connectors = []
            dropped.skills = PluginOperationsTests.package(version: "3.0.0").skills
            try PluginUpdateService.reconcileAll(modelContext: env.context, packages: [dropped], mode: .release,
                approvalRecords: PluginOperationsTests.approvals([dropped]))
            CapabilityResolutionInputs.$pinned.withValue(CapabilityResolutionTestSupport.inputs(packages: [dropped])) {
                #expect(!env.accounts(of: task).contains(second))
            }
        }
    }

    @Test("Setting up another workspace from this one does not take the keys of an off connection")
    func setupCopySkipsIt() throws {
        try Fixture.run { env in
            let only = try env.add("Only"), second = try env.add("Second")
            try env.turn(only, on: false)
            let copied = CapabilitySetupCopier().installationInputs(for: env.package, from: env.workspace)
            #expect(!copied.credentialInputs.values.contains { $0.contains("only") })
            #expect(!copied.baseURLOverrides.values.contains { $0.contains("only") })
            #expect(env.accounts(of: try env.addTask()) == [second])
        }
    }

    @Test("A copy of an off connection is off")
    func duplicateKeepsItOff() throws {
        try Fixture.run { env in
            let first = try env.add("First"), second = try env.add("Second")
            try env.turn(second, on: false)
            let copy = try ConnectorCredentialDuplication.duplicate(env.account(second), in: env.workspace, modelContext: env.context)
            #expect(ConnectionSwitch.isOff(copy.id, in: env.workspace))
            #expect(env.accounts(of: try env.addTask()) == [first])
        }
    }

    @Test("Off holds when the connection got a new ID on its way through a file")
    func offHoldsForANewID() throws {
        try Fixture.run { env in
            let first = try env.add("First"), second = try env.add("Second")
            try env.turn(second, on: false)
            // What an import does: the setting is kept as it was written, and
            // the account under it is a new row with the binding's old date.
            let activation = try #require(env.activation())
            let old = try #require(activation.bindings.first { $0.account?.id == second })
            let copy = Connector(name: "Second", serviceType: "jira", baseURL: "https://second.example.org", authMethod: "basic")
            copy.workspace = env.workspace
            CapabilityResourceOrigin.stamp(copy, package: env.package, componentID: env.component)
            env.context.insert(copy)
            let date = old.createdAt
            WorkspaceCapabilityActivation.unbind(try env.account(second), from: activation)
            WorkspaceCapabilityActivation.bind(copy, toComponent: env.component, of: activation, createdAt: date)
            try env.context.save()
            #expect(ConnectionSwitch.isOff(copy.id, in: env.workspace))
            #expect(env.accounts(of: try env.addTask()) == [first])
        }
    }

    @Test("The last one is still the last one when it got a new ID on its way through a file")
    func lastHoldsForANewID() throws {
        try Fixture.run { env in
            let only = try env.add("Only")
            try env.turn(only, on: false)
            let activation = try #require(env.activation())
            let date = try #require(activation.bindings.first { $0.account?.id == only }).createdAt
            let copy = Connector(name: "Only", serviceType: "jira", baseURL: "https://only.example.org", authMethod: "basic")
            copy.workspace = env.workspace
            CapabilityResourceOrigin.stamp(copy, package: env.package, componentID: env.component)
            env.context.insert(copy)
            WorkspaceCapabilityActivation.unbind(try env.account(only), from: activation)
            WorkspaceCapabilityActivation.bind(copy, toComponent: env.component, of: activation, createdAt: date)
            try env.context.save()
            #expect(ConnectionSwitch.switchedOffAccountIDs(in: env.workspace) == [copy.id])
            #expect(env.accounts(of: try env.addTask()).isEmpty)

            try env.turn(copy.id, on: true)
            #expect(ConnectionSwitch.switchedOffAccountIDs(in: env.workspace).isEmpty)
            #expect(env.accounts(of: try env.addTask()) == [copy.id])
        }
    }

    @Test("The projects of a workspace come along in a file, also while its capability is not on this Mac")
    func projectsHoldForANewID() throws {
        try Fixture.run(shipped: true) { env in
            let first = try env.add("First", projects: "ALL"), second = try env.add("Second")
            try env.service.setWorkspaceSettings(.init(projects: "OPS"), of: first, package: env.package, in: env.workspace, modelContext: env.context)
            try env.turn(second, on: false)
            let digest = try #require(env.activation()).recordedDigest
            try #require(!digest.isEmpty)
            let file = try #require(WorkspaceConfigManager.export(workspace: env.workspace, modelContext: env.context))
            @MainActor func imported(_ verifier: WorkspaceConfigManager.CapabilityImportVerifier) throws -> (Workspace, first: Connector, second: Connector) {
                let target = try ModelContainer(
                    for: ASTRASchema.current, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
                Self.retained.append(target)
                let workspace = WorkspaceConfigManager.importWorkspaceResult(
                    from: file, modelContext: target.mainContext, capabilityTrust: .validate(verifier)).workspace
                return (workspace, try #require(workspace.connectors.first { $0.name == "First" }),
                        try #require(workspace.connectors.first { $0.name == "Second" }))
            }

            let here = try imported(.init(
                approvedPackageIDs: [env.package.id], installedPackageIDs: [env.package.id], availablePackIDs: [],
                declaredComponentIDs: [env.package.id: Set(PluginRuntimeProjection.componentIDs(of: env.package))],
                installedContentDigests: [env.package.id: digest],
                connectorComponents: WorkspaceConfigManager.CapabilityImportVerifier.connectorComponents(of: [env.package])))
            let activation = try #require(WorkspaceCapabilityActivation.activation(for: env.package.id, in: here.0))
            try #require(here.first.id != first && ConnectionSwitch.boundAccountIDs(on: activation) == [here.first.id, here.second.id])
            #expect(ConnectionSwitch.projects(of: here.first.id, on: activation) == "OPS")
            #expect(ConnectionSwitch.offAccountIDs(in: here.0) == [here.second.id])
            // No key is about an account that is not there.
            #expect(!activation.configKeys.contains { $0.hasSuffix(first.uuidString) || $0.hasSuffix(second.uuidString) })

            let waiting = try imported(.init(approvedPackageIDs: [], installedPackageIDs: [], availablePackIDs: []))
            let pending = try #require(WorkspaceCapabilityActivation.pendingImport(pluginID: env.package.id, in: waiting.0))
            let key = PluginActivation.settingKey(
                componentID: env.component, key: ConnectionSwitch.projectsPrefix + waiting.first.id.uuidString)
            #expect(pending.settings?[key] == "OPS")
        }
    }

    @Test("Without a mark nothing is filtered and nothing is written")
    func noMarkNoChange() throws {
        try Fixture.run { env in
            let first = try env.add("First"), second = try env.add("Second")
            #expect(ConnectionSwitch.offAccountIDs(in: env.workspace).isEmpty)
            #expect(env.activation()?.configKeys.contains { $0.contains("ASTRA_CONNECTION") } == false)
            #expect(ConnectionSwitch.onAccountIDs(in: env.workspace) == env.accounts(of: try env.addTask()))
            #expect(env.accounts(of: try env.addTask()) == [first, second])
        }
    }

    @Test("The lists of what a workspace uses leave an off connection out, and ask nothing for it")
    func listsLeaveItOut() throws {
        var wiki = PluginConnector(
            name: "Wiki", serviceType: "wiki", icon: "book", description: "Wiki",
            baseURL: "https://wiki.example.com", authMethod: "bearer",
            credentialHints: [.init(key: "WIKI_TOKEN", hint: "Token")], configHints: [], notes: "")
        wiki.id = "wiki"
        let wikiComponent = CapabilityResourceOrigin.componentID(for: wiki)
        try Fixture.run(edit: { $0.connectors.append(wiki) }) { env in
            let first = try env.add("First"), second = try env.add("Second")
            let pages = try env.service.addConnection(
                .init(name: "Pages", address: "https://pages.example.org", values: ["WIKI_TOKEN": "pages-token"]),
                of: env.package, component: wikiComponent, in: env.workspace,
                modelContext: env.context, approvalStore: env.approvals)
            @MainActor func state() -> CapabilityPackageState {
                CapabilityPackageState(package: env.package, workspace: env.workspace,
                    capabilities: WorkspaceCapabilities(workspace: env.workspace, packageDefinitions: [env.package]))
            }
            try #require(Set(state().linkedConnectors.map(\.id)) == [first, second, pages])
            try env.turn(second, on: false)
            try env.turn(pages, on: false)
            #expect(state().isEnabled)
            #expect(state().linkedConnectors.map(\.id) == [first] && state().missingConnectors.isEmpty)
            #expect(!state().readiness.messages.contains { $0.contains("Wiki") })
        }
    }

    @Test("The query shelf does not take the project of an off connection")
    func shelfLeavesItOut() throws {
        try Fixture.run(shipped: true, id: "gcloud-workflow") { env in
            @MainActor func add(_ name: String) throws -> UUID {
                try env.service.addConnection(.init(name: name, address: "", values: ["GCP_PROJECT": "\(name.lowercased())-project"]),
                    of: env.package, component: env.component, in: env.workspace, modelContext: env.context, approvalStore: env.approvals)
            }
            let first = try add("First"), second = try add("Second")
            @MainActor func projects() -> [String] { ShelfQuerySession().availableConnections(for: env.workspace).compactMap(\.projectID) }
            try env.turn(first, on: false)
            #expect(projects() == ["second-project"])
            try env.turn(first, on: true)
            try env.turn(second, on: false)
            #expect(projects() == ["first-project"])
        }
    }

    @Test("With its only connection off, the query shelf offers no BigQuery")
    func shelfOffersNothingWithoutItsOnlyConnection() throws {
        try Fixture.run(shipped: true, id: "gcloud-workflow") { env in
            let only = try env.service.addConnection(.init(name: "Only", address: "", values: ["GCP_PROJECT": "only-project"]),
                of: env.package, component: env.component, in: env.workspace, modelContext: env.context, approvalStore: env.approvals)
            @MainActor func offered() -> [DatabaseConnection] { ShelfQuerySession().availableConnections(for: env.workspace) }
            try #require(offered().compactMap(\.projectID) == ["only-project"])

            try env.turn(only, on: false)
            // Its capability went off with it, so its own switch is not off.
            try #require(ConnectionSwitch.offAccountIDs(in: env.workspace).isEmpty)
            #expect(offered().map(\.id) == [DatabaseConnection.editOnly.id])
            #expect(ConnectionSwitch.onAccounts(in: env.workspace).isEmpty)
        }
    }

    @Test("Turned on in a second workspace, both query shelves have its project, each until it is off there")
    func shelvesOfTwoWorkspacesShareAConnection() throws {
        try Fixture.run(shipped: true, id: "gcloud-workflow") { env in
            let id = try env.service.addConnection(.init(name: "Both", address: "", values: ["GCP_PROJECT": "both-project"]),
                of: env.package, component: env.component, in: env.workspace, modelContext: env.context, approvalStore: env.approvals)
            let other = try env.addWorkspace("Other")
            try env.turn(id, on: true, in: other)
            @MainActor func projects(_ workspace: Workspace) -> [String] {
                ShelfQuerySession().availableConnections(for: workspace).compactMap(\.projectID)
            }
            // Shared now: it is in no workspace's own list.
            try #require(env.workspace.connectors.isEmpty && other.connectors.isEmpty)
            for workspace in [env.workspace, other] {
                #expect(projects(workspace) == ["both-project"])
                #expect(ConnectionSwitch.onAccounts(in: workspace).map(\.id) == [id])
            }

            try env.turn(id, on: false)
            #expect(projects(env.workspace).isEmpty)
            #expect(projects(other) == ["both-project"])
        }
    }

    @Test("The accounts that are on: a shared one the workspace lists too, and the default first")
    func onAccountsHaveTheListedOnes() throws {
        try Fixture.run { env in
            let first = try env.add("First"), second = try env.add("Second")
            try env.service.makeDefaultConnection(second, of: env.package, in: env.workspace, modelContext: env.context)
            let listed = Connector(name: "Listed", serviceType: "custom", baseURL: "https://listed.example.org", authMethod: "none")
            listed.isGlobal = true
            env.context.insert(listed)
            WorkspaceCapabilityActivation.mutate(env.workspace) { $0.enableGlobalConnector(listed.id.uuidString) }
            try env.context.save()
            #expect(ConnectionSwitch.onAccounts(in: env.workspace).map(\.id) == [second, first, listed.id])
            // A caller that has the shared rows gives them; none is fetched.
            #expect(ConnectionSwitch.onAccounts(in: env.workspace, listed: []).map(\.id) == [second, first])
        }
    }

    @Test("The projects of a workspace are what its tasks see; the connection keeps its own")
    func projectsAreLaidOverTheCopy() throws {
        try Fixture.run(shipped: true) { env in
            let first = try env.add("First", projects: "ALL")
            let other = try env.addWorkspace("Other")
            try env.turn(first, on: true, in: other)
            try env.service.setWorkspaceSettings(.init(projects: "OPS, WEB"), of: first, package: env.package, in: env.workspace, modelContext: env.context)
            func projects(_ task: AgentTask) -> String? {
                TaskCapabilityResolver(task: task).resourceInventory.connectors.first { $0.id == first }?.configValue("JIRA_PROJECTS")
            }
            #expect(projects(try env.addTask())?.contains("OPS") == true)
            #expect(projects(try env.addTask())?.contains("ALL") == false)
            #expect(projects(try env.addTask(in: other)) == "ALL")
            #expect(try env.account(first).configValue("JIRA_PROJECTS") == "ALL")

            try env.service.setWorkspaceSettings(.init(projects: " "), of: first, package: env.package, in: env.workspace, modelContext: env.context)
            #expect(projects(try env.addTask()) == "ALL")
        }
    }
}
