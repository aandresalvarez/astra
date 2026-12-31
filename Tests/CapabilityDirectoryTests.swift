import Foundation
import SwiftData
import Testing
import ASTRACore
import ASTRAModels
@testable import ASTRAPersistence
@testable import ASTRA

@MainActor
@Suite("The directory of capabilities", .serialized)
struct CapabilityDirectoryTests {
    private typealias Fixture = CapabilityConnectionFixture

    private func entry(_ env: Fixture, catalog: CapabilityDirectoryCatalog? = nil, checks: [UUID: CapabilityConnectionCheck] = [:]) throws -> CapabilityEntry? {
        try CapabilityDirectoryBuilder.entries(catalog ?? .init(packages: [env.package]), checks: checks, modelContext: env.context)
            .first { $0.id == env.package.id }
    }

    @Test("Says where each connection is on, and where it is known and off")
    func placesFollowTheSwitches() throws {
        try Fixture.run(shipped: true) { env in
            let first = try env.add("First", projects: "ALL"), second = try env.add("Second")
            let other = try env.addWorkspace("Other")
            try env.turn(first, on: true, in: other)
            try env.turn(first, on: false)
            try env.service.setWorkspaceSettings(.init(projects: "OPS"), of: first, package: env.package, in: other, modelContext: env.context)
            let check = CapabilityConnectionCheck(result: .works, date: Date())

            let entry = try #require(try entry(env, checks: [first: check]))
            let connection = try #require(entry.connections.first { $0.id == first })
            #expect(connection.onIn.map(\.name) == ["Other"] && connection.offIn.map(\.name) == [env.workspace.name])
            #expect(connection.onIn.first?.projects == "OPS" && connection.projects == "ALL")
            #expect(connection.isOn(in: other.id) && !connection.isOn(in: env.workspace.id))
            #expect(connection.lastCheck == check)
            #expect(connection.settings == ["JIRA_PROJECTS": "ALL"])
            #expect(entry.connections.first { $0.id == second }?.onIn.map(\.isDefault) == [true])
            #expect(Set(entry.onIn.map(\.name)) == [env.workspace.name, "Other"])
            #expect(entry.isYours && entry.takesConnections && entry.isInstalled && !entry.canRemove && entry.source == "ASTRA")
        }
    }

    @Test("An archived workspace keeps its place in the lists, at the end and marked")
    func archivedPlaces() throws {
        try Fixture.run(shipped: true) { env in
            let first = try env.add("First")
            let old = try env.addWorkspace("A first name")
            try env.turn(first, on: true, in: old)
            old.archivedAt = Date()
            old.tileLetters = "ZZ"
            try env.context.save()

            let entry = try #require(try entry(env))
            let connection = try #require(entry.connections.first { $0.id == first })
            #expect(connection.onIn.map(\.name) == [env.workspace.name, "A first name"])
            #expect(connection.onIn.map(\.isArchived) == [false, true])
            #expect(entry.onIn.map(\.isArchived) == [false, true])
            #expect(entry.onIn.last?.tile.letters == "ZZ")
            // Removed, it is lost there too.
            let scope = try env.service.removalScope(of: first, modelContext: env.context)
            #expect(Set(scope.workspaces.map(\.id)) == [env.workspace.id, old.id])
            #expect(try env.service.removalEffects(of: first, modelContext: env.context).turnsOff.values
                .flatMap { $0 }.contains("A first name (archived)"))
        }
    }

    @Test("A token an old account kept among its settings is not shown")
    func oldPlainTokensAreNotShown() throws {
        try Fixture.run { env in
            let id = try env.add("First")
            let account = try env.account(id)
            account.configKeys = ["TENANT"]
            account.configValues = ["looks-like-a-token"]
            try env.context.save()
            #expect(try entry(env)?.connections.first?.settings.isEmpty == true)
        }
    }

    @Test("Agrees with what tasks get")
    func agreesWithTheResolver() throws {
        try Fixture.run { env in
            _ = try env.add("First")
            let second = try env.add("Second")
            _ = try env.add("Third")
            try env.turn(second, on: false)
            let on = try #require(try entry(env)).connections.filter { $0.isOn(in: env.workspace.id) }.map(\.id)
            #expect(Set(on) == env.accounts(of: try env.addTask()))
        }
    }

    @Test("One nobody uses is more to add; one without a definition can only be removed")
    func unusedAndMissing() throws {
        try Fixture.run { env in
            #expect(try entry(env)?.isYours == false)
            _ = try env.add("First")
            let missing = try #require(try entry(env, catalog: .init()))
            #expect(!missing.isInstalled && missing.isYours && missing.canRemove && !missing.takesConnections)
        }
    }

    @Test("A new version says whether it is here already or at its source")
    func newVersions() throws {
        try Fixture.run { env in
            _ = try env.add("First")
            #expect(try entry(env)?.newVersion == nil)
            #expect(try entry(env, catalog: .init(packages: [env.package], sources: [env.package.id: "Team"], offers: [env.package.id: "2.0.0"]))?.newVersion == .offered("2.0.0"))
            var newer = env.package
            newer.version = "2.0.0"
            #expect(try entry(env, catalog: .init(packages: [newer], offers: [env.package.id: "3.0.0"]))?.newVersion == .installed)
        }
    }

    @Test("Follows a save without being asked, and shows a new check at once")
    func followsSaves() async throws {
        let (container, package) = try Self.savedCapability()
        let checks = CapabilityConnectionCheckStore(defaults: InMemoryDefaults([:]))
        let directory = CapabilityDirectory(checks: checks, readCatalog: { CapabilityDirectoryCatalog(packages: [package]) })
        directory.start(modelContext: container.mainContext)
        directory.start(modelContext: container.mainContext)
        await directory.settle()
        #expect(directory.isLoaded && directory.entries.map(\.id) == [package.id])
        #expect(directory.entry(package.id)?.connections.isEmpty == true)

        let account = Connector(name: "First", serviceType: "jira", baseURL: "https://first.example.org", authMethod: "basic")
        CapabilityResourceOrigin.stamp(account, package: package, componentID: CapabilityResourceOrigin.componentID(for: package.connectors[0]))
        account.isGlobal = true
        container.mainContext.insert(account)
        try container.mainContext.save()
        CapabilityCatalogPersistenceEvents.post(.global)
        for _ in 0..<2_000 where directory.connection(account.id) == nil {
            await Task.yield()
            await directory.settle()
            try await Task.sleep(for: .milliseconds(1))
        }
        #expect(directory.connection(account.id)?.name == "First")

        checks.remember(.init(result: .noAnswer, date: Date()), of: account.id)
        #expect(directory.connection(account.id)?.lastCheck?.result == .noAnswer)
        checks.forget(account.id)
        #expect(directory.connection(account.id)?.lastCheck == nil)
    }

    private static var retained: [ModelContainer] = []

    private static func savedCapability() throws -> (ModelContainer, PluginPackage) {
        let container = try ModelContainer(for: ASTRASchema.current, migrationPlan: ASTRAMigrationPlan.self,
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true)])
        retained.append(container)
        return (container, Fixture.definition(id: "directory-" + UUID().uuidString.lowercased()))
    }
}
