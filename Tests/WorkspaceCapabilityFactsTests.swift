import Foundation
import SwiftData
import Testing
import ASTRACore
import ASTRAModels
import ASTRAPersistence
@testable import ASTRA

/// What the Capabilities page says a workspace has, against what a task of that
/// workspace gets.
@Suite("Workspace capability facts")
@MainActor
struct WorkspaceCapabilityFactsTests {
    private typealias Facts = WorkspaceCapabilityFacts

    /// Retained for the process: a released container traps a later suite.
    private static var retained: [ModelContainer] = []

    private struct Fixture {
        let context: ModelContext
        let workspace: Workspace

        @MainActor
        init() throws {
            let container = try ModelContainer(
                for: ASTRASchema.current, configurations: ModelConfiguration(isStoredInMemoryOnly: true)
            )
            WorkspaceCapabilityFactsTests.retained.append(container)
            context = container.mainContext
            workspace = Workspace(name: "Example reports", primaryPath: "")
            context.insert(workspace)
        }

        @MainActor
        func jira(_ name: String) throws -> Connector {
            let spec = try #require(PluginCatalog.builtInPackages.first { $0.id == "jira-workflow" }?.connectors.first)
            let account = Connector(name: name, serviceType: "jira", baseURL: "https://jira.example.org", authMethod: spec.authMethod)
            account.workspace = workspace
            context.insert(account)
            #expect(workspace.testBind(account, toPlugin: "jira-workflow", component: spec))
            return account
        }

        @MainActor
        func facts(
            packages: [PluginPackage] = PluginCatalog.builtInPackages, policy: PackResolvedPolicy = .empty
        ) throws -> Facts {
            Facts(
                workspace: workspace,
                globalSkills: try context.fetch(FetchDescriptor<Skill>()).filter(\.isGlobal),
                globalConnectors: try context.fetch(FetchDescriptor<Connector>()).filter(\.isGlobal),
                globalTools: try context.fetch(FetchDescriptor<LocalTool>()).filter(\.isGlobal),
                catalog: ApprovedCapabilitiesSnapshot(packages: packages, records: [], packPolicy: policy)
            )
        }

        /// What a new task of the workspace gets, by the rules of a run.
        @MainActor
        func given() -> Set<UUID> {
            let task = AgentTask(title: "Example task", goal: "example", workspace: workspace)
            context.insert(task)
            return Set(TaskCapabilityResolver(task: task, secretStore: MockSecretStore()).resourceInventory.connectors.map(\.id))
        }
    }

    /// Plugins, and one of everything that a person can make.
    private func filled() throws -> Fixture {
        let fixture = try Fixture()
        let workspace = fixture.workspace, context = fixture.context
        workspace.testEnabledCapabilityIDs = ["github-workflow", "jira-workflow"]
        _ = try fixture.jira("Team Jira")
        _ = try fixture.jira("Support Jira")

        let checklist = Skill(name: "Release checklist", skillDescription: "Steps for a release")
        checklist.workspace = workspace
        context.insert(checklist)
        let attached = Connector(name: "Checklist service", baseURL: "https://checklist.example.org")
        attached.workspace = workspace
        attached.skill = checklist
        context.insert(attached)

        let own = Connector(name: "Example service", baseURL: "https://service.example.org")
        own.workspace = workspace
        context.insert(own)
        let tool = LocalTool(name: "Example search", toolType: "mcp", command: "example-search")
        tool.workspace = workspace
        context.insert(tool)

        let sharedSkill = Skill(name: "House style", skillDescription: "How we write")
        sharedSkill.isGlobal = true
        context.insert(sharedSkill)
        let sharedConnector = Connector(name: "Shared service", baseURL: "https://shared.example.org")
        sharedConnector.isGlobal = true
        context.insert(sharedConnector)
        let sharedTool = LocalTool(name: "Shared lint", toolType: "cli", command: "example-lint")
        sharedTool.isGlobal = true
        context.insert(sharedTool)
        WorkspaceCapabilityActivation.mutate(workspace) {
            $0.globalSkillIDs = [sharedSkill.id.uuidString]
            $0.globalConnectorIDs = [sharedConnector.id.uuidString]
            $0.globalToolIDs = [sharedTool.id.uuidString]
        }
        try context.save()
        return fixture
    }

    @Test("Everything that a task gets here has a row that is on")
    func nothingATaskGetsIsMissing() throws {
        let fixture = try filled()
        let facts = try fixture.facts()
        let task = AgentTask(title: "Example task", goal: "example", workspace: fixture.workspace)
        fixture.context.insert(task)
        let given = TaskCapabilityResolver(task: task, secretStore: MockSecretStore()).resourceInventory
        #expect(!given.connectors.isEmpty)
        #expect(!given.localTools.isEmpty)

        let on = facts.items.filter(\.isOn)
        let onIDs = Set(on.map(\.id))
        let connections = Set(on.flatMap(\.connections).filter(\.isOn).map(\.id))
        for connector in given.connectors {
            let isShown = connections.contains(connector.id) || onIDs.contains(Facts.ownID(.connector, connector.id))
                || connector.skill.map { onIDs.contains(Facts.ownID(.skill, $0.id)) } == true
            #expect(isShown, "\(connector.name)")
        }
        for tool in given.localTools {
            // A tool of a capability is part of its row.
            let isShown = onIDs.contains(Facts.ownID(.tool, tool.id)) || onIDs.contains(tool.originPackageID ?? "")
                || tool.skill.map { onIDs.contains(Facts.ownID(.skill, $0.id)) } == true
            #expect(isShown, "\(tool.name)")
        }
        let shared = try fixture.context.fetch(FetchDescriptor<Skill>()).filter(\.isGlobal)
        for skill in WorkspaceCapabilities(workspace: fixture.workspace, globalSkills: shared).activeSkills {
            #expect(
                onIDs.contains(Facts.ownID(.skill, skill.id)) || onIDs.contains(skill.originPackageID ?? ""),
                "\(skill.name)"
            )
        }
    }

    @Test("A connection that is on in the list is one that a task gets")
    func nothingIsOnThatATaskDoesNotGet() throws {
        let fixture = try filled()
        let task = AgentTask(title: "Example task", goal: "example", workspace: fixture.workspace)
        fixture.context.insert(task)
        func given() -> Set<UUID> {
            Set(TaskCapabilityResolver(task: task, secretStore: MockSecretStore()).resourceInventory.connectors.map(\.id))
        }
        let jira = try #require(try fixture.facts().item("jira-workflow"))
        #expect(jira.connections.count == 2)
        #expect(jira.connections.filter(\.isDefault).count == 1)
        let before = given()
        #expect(jira.connections.allSatisfy { $0.isOn && before.contains($0.id) })

        fixture.workspace.testEnabledCapabilityIDs = ["github-workflow"]
        let off = try #require(try fixture.facts().item("jira-workflow"))
        #expect(!off.isOn)
        // It keeps its connections, so turning it on is one press.
        #expect(off.connections.count == 2)
        let after = given()
        #expect(off.connections.allSatisfy { !$0.isOn && !after.contains($0.id) })
    }

    @Test("A connection that is on without a reason is one that a task gets, and the others say why")
    func reasons() throws {
        let fixture = try Fixture()
        let workspace = fixture.workspace, context = fixture.context
        workspace.testEnabledCapabilityIDs = ["jira-workflow"]
        _ = try fixture.jira("Team Jira")
        try fixture.jira("On this Mac").baseURL = "http://localhost:8080"
        try fixture.jira("Open address").baseURL = "http://jira.example.org"
        let old = try fixture.jira("Old sign-in")
        old.originPackageID = "jira-workflow"
        old.authMethod = "example-old-method"

        // Only the list of shared connections brings these.
        var listed: [String] = []
        for (name, address, method) in [
            ("Listed, old sign-in", "https://old.example.org", "example-old-method"),
            ("Listed, open address", "http://listed.example.org", old.authMethod)
        ] {
            let shared = Connector(name: name, serviceType: "jira", baseURL: address, authMethod: method)
            shared.isGlobal = true
            shared.originPackageID = "jira-workflow"
            context.insert(shared)
            listed.append(shared.id.uuidString)
        }
        WorkspaceCapabilityActivation.mutate(workspace) { $0.globalConnectorIDs = listed }
        for (name, address) in [("Own service", "https://own.example.org"), ("Own open service", "http://own.example.org")] {
            let own = Connector(name: name, baseURL: address, authMethod: "bearer")
            own.workspace = workspace
            context.insert(own)
        }
        try context.save()

        let facts = try fixture.facts(), given = fixture.given()
        let jira = try #require(facts.item("jira-workflow"))
        #expect(jira.connections.count == 6)
        for connection in jira.connections {
            #expect(connection.isOn, "\(connection.name)")
            #expect((connection.obstacle == nil) == given.contains(connection.id), "\(connection.name)")
        }
        let reasons = Dictionary(uniqueKeysWithValues: jira.connections.map { ($0.name, $0.obstacle) })
        #expect(reasons["Old sign-in"] == .signsInAnotherWay)
        #expect(reasons["Open address"] == .unsafeAddress)
        #expect(reasons["Listed, open address"] == .unsafeAddress)
        // The list is a choice of its own, and a run follows it.
        #expect(reasons["Listed, old sign-in"] == .some(nil))

        for own in try context.fetch(FetchDescriptor<Connector>()).filter({ $0.name.hasPrefix("Own") }) {
            let item = try #require(facts.item(Facts.ownID(.connector, own.id)))
            #expect((item.obstacle == nil) == given.contains(own.id), "\(own.name)")
        }

        let group = try #require(WorkspaceCapabilityGroup.all(in: facts, library: .init()).first { $0.id == "jira-workflow" })
        #expect(Set(group.usable.map(\.id)) == given.intersection(jira.connections.map(\.id)))
        for connection in group.connections {
            let line = WorkspaceCapabilityWords.detail(of: connection)
            #expect(line == connection.obstacle?.sentence ?? ConnectionAddress.shown(connection.address))
            // The one row of a capability with one connection says it too.
            guard let obstacle = connection.obstacle else { continue }
            #expect(WorkspaceCapabilityWords.detail(of: group, merging: connection) == obstacle.sentence)
        }
    }

    @Test("The reason goes when the connection is off or repaired")
    func reasonsGo() throws {
        let fixture = try Fixture()
        fixture.workspace.testEnabledCapabilityIDs = ["jira-workflow"]
        let account = try fixture.jira("Team Jira")
        account.baseURL = "http://jira.example.org"
        func connection() throws -> Facts.Connection? { try fixture.facts().item("jira-workflow")?.connections.first }
        #expect(try connection()?.obstacle == .unsafeAddress)
        ConnectionSwitch.setOff(true, accountID: account.id, in: fixture.workspace)
        #expect(try connection()?.isOn == false)
        #expect(try connection()?.obstacle == nil)
        ConnectionSwitch.setOff(false, accountID: account.id, in: fixture.workspace)
        account.baseURL = "https://jira.example.org"
        #expect(try connection()?.obstacle == nil)
        #expect(fixture.given().contains(account.id))
    }

    @Test("A capability that a policy stops says so, and no task gets its connection")
    func stoppedByPolicy() throws {
        let fixture = try Fixture()
        let workspace = fixture.workspace
        workspace.testEnabledCapabilityIDs = ["jira-workflow"]
        let account = try fixture.jira("Team Jira")
        #expect(try fixture.facts().item("jira-workflow")?.obstacle == nil)
        #expect(fixture.given().contains(account.id))

        // Nobody can say what a pack that is not here allows, so nothing runs.
        workspace.enabledPackIDs = ["example.pack.not-here"]
        let facts = try fixture.facts(policy: PackWorkspacePolicyProvider.resolvedPolicy(for: workspace))
        let item = try #require(facts.item("jira-workflow"))
        #expect(item.isOn)
        #expect(item.obstacle == .stopped)
        #expect(!fixture.given().contains(account.id))
        #expect(WorkspaceCapabilityWords.obstacle(item.obstacle)?.isEmpty == false)
    }

    @Test("In All capabilities such a connection says the same and never that it works")
    func reasonOnThePageOfTheConnection() throws {
        let fixture = try Fixture()
        fixture.workspace.testEnabledCapabilityIDs = ["jira-workflow"]
        let works = try fixture.jira("Team Jira"), open = try fixture.jira("Open address"), old = try fixture.jira("Old sign-in")
        open.baseURL = "http://jira.example.org"
        old.originPackageID = "jira-workflow"
        old.authMethod = "example-old-method"
        try fixture.context.save()
        let check = CapabilityConnectionCheck(result: .works, date: Date())
        let entries = try CapabilityDirectoryBuilder.entries(
            .init(packages: PluginCatalog.builtInPackages), checks: [works.id: check, open.id: check, old.id: check],
            modelContext: fixture.context
        )
        let shown = try #require(entries.first { $0.id == "jira-workflow" }).connections
        let here = try #require(try fixture.facts().item("jira-workflow")).connections
        #expect(shown.count == 3)
        for connection in shown {
            #expect(connection.obstacle == here.first { $0.id == connection.id }?.obstacle, "\(connection.name)")
            #expect(ConnectionCheckText.mark(of: connection) == (connection.id == works.id ? .works : .needsYou))
        }
    }

    @Test("A capability of ASTRA says what it is for in plain words, as in All capabilities")
    func plainSummaries() throws {
        let fixture = try Fixture()
        fixture.workspace.testEnabledCapabilityIDs = ["github-workflow"]
        let item = try #require(try fixture.facts().item("github-workflow"))
        #expect(item.detail == CapabilityGuide.bundled["github-workflow"]?.summary)
        let directory = CapabilityDirectory(entries: try CapabilityDirectoryBuilder.entries(
            .init(packages: PluginCatalog.builtInPackages), checks: [:], modelContext: fixture.context
        ), isLoaded: true)
        #expect(WorkspaceCapabilityLibrary(directory).entries.first { $0.id == "github-workflow" }?.detail == item.detail)
    }

    @Test("What a person made says whether it can be turned off")
    func ownThings() throws {
        let fixture = try filled()
        let facts = try fixture.facts()
        func item(_ name: String) throws -> Facts.Item { try #require(facts.items.first { $0.name == name }, "\(name)") }
        for name in ["Release checklist", "Example service", "Example search"] {
            #expect(try item(name).isOn)
            #expect(try !item(name).canSwitch, "\(name) exists only here")
        }
        for name in ["House style", "Shared service", "Shared lint"] {
            #expect(try item(name).isOn)
            #expect(try item(name).canSwitch, "\(name) is shared")
        }
        // The connection of a skill comes and goes with the skill.
        #expect(!facts.items.contains { $0.name == "Checklist service" })

        WorkspaceCapabilityActivation.mutate(fixture.workspace) {
            $0.globalSkillIDs = []
            $0.globalConnectorIDs = []
            $0.globalToolIDs = []
        }
        let off = try fixture.facts()
        for name in ["House style", "Shared service", "Shared lint"] {
            #expect(off.items.first { $0.name == name }?.isOn == false, "\(name) keeps its row")
        }
    }

    @Test("The tab, the Overview and the page count the same things")
    func oneCount() throws {
        let fixture = try filled()
        fixture.workspace.testEnabledCapabilityIDs += ["left-the-library"]
        let facts = try fixture.facts()
        let rows = WorkspaceShellCapabilityRows()
        rows.show(facts, for: fixture.workspace)

        let counts = WorkspaceSectionCounts(
            workspace: fixture.workspace, apps: 0, capabilityRows: rows[fixture.workspace]
        )
        #expect(counts.capabilities == facts.items.filter(\.isOn).count)
        #expect(rows.facts(of: fixture.workspace) == facts)
    }

    @Test("A capability that left this Mac has a row, and no switch")
    func missingPackage() throws {
        let fixture = try Fixture()
        fixture.workspace.testEnabledCapabilityIDs = ["left-the-library"]
        let item = try #require(try fixture.facts().item("left-the-library"))
        #expect(item.isOn)
        #expect(item.obstacle == .missing)
        #expect(!item.canSwitch)
        #expect(WorkspaceCapabilityWords.obstacle(item.obstacle)?.isEmpty == false)
        // It has no name to show, so the Overview does not name it.
        #expect(try fixture.facts().homeRows.isEmpty)
    }

    @Test("Names are in the order of a person, and equal ones keep their place")
    func order() {
        #expect(Facts.isBefore(("Example 2", "b"), ("Example 10", "a")))
        #expect(Facts.isBefore(("jira", "a"), ("Jira", "b")) != Facts.isBefore(("Jira", "b"), ("jira", "a")))
        #expect(Facts.isBefore(("Jira", "a"), ("Jira", "b")))
        #expect(!Facts.isBefore(("Jira", "b"), ("Jira", "a")))
    }
}
