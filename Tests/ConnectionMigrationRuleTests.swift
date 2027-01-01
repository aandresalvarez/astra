import Foundation
import SwiftData
import Testing
import ASTRACore
import ASTRAModels
@testable import ASTRAPersistence
@testable import ASTRA

/// The launch pass moves old rows. It never turns a connection on by itself.
@MainActor
@Suite("The launch pass turns no connection on", .serialized)
struct ConnectionMigrationRuleTests {
    private typealias Fixture = CapabilityConnectionFixture

    @Test("A shared connection that is on in one workspace is not bound in another that has the capability")
    func notIntoAnotherWorkspace() throws {
        try Fixture.run { env in
            let shared = try env.add("First")
            let third = try env.addWorkspace("Third")
            try env.turn(shared, on: true, in: third)
            let other = try env.addWorkspace("Other")
            let own = try env.add("Second", to: other)
            // Its own connection is gone: nothing in "Other" speaks for the
            // shared one, and the pass must not think it does.
            let scope = try env.service.removalScope(of: own, modelContext: env.context)
            try PluginOperations.deleteAccount(env.account(own), modelContext: env.context, confirmedScope: scope)
            try #require(env.activation(in: other)?.isEnabled == true)

            #expect(!PluginActivationMigration.needsMigration(modelContext: env.context, packages: [env.package]))
            _ = try PluginActivationMigration.migrate(modelContext: env.context, packages: [env.package])

            #expect(env.activation(in: other)?.bindings.filter { !$0.isDeleted }.isEmpty == true)
            #expect(env.accounts(of: try env.addTask(in: other)).isEmpty)
            #expect(env.accounts(of: try env.addTask(in: third)) == [shared])
        }
    }

    @Test("A shared connection whose last workspace was deleted stays off everywhere")
    func notAfterItsLastWorkspaceIsGone() throws {
        try Fixture.run { env in
            let shared = try env.add("First")
            let last = try env.addWorkspace("Last")
            try env.turn(shared, on: true, in: last)
            try env.turn(shared, on: false)
            _ = try env.add("Second")
            let activation = try #require(env.activation())
            // The first workspace forgot it altogether; then the last one goes.
            WorkspaceCapabilityActivation.unbind(try env.account(shared), from: activation)
            env.context.delete(last)
            try env.context.save()
            let account = try env.account(shared)
            try #require(account.accountBindings.filter { !$0.isDeleted }.isEmpty)
            let before = env.accounts(of: try env.addTask())

            #expect(!PluginActivationMigration.needsMigration(modelContext: env.context, packages: [env.package]))
            _ = try PluginActivationMigration.migrate(modelContext: env.context, packages: [env.package])

            #expect(account.accountBindings.filter { !$0.isDeleted }.isEmpty)
            #expect(account.originPackageID == env.package.id)
            #expect(env.accounts(of: try env.addTask()) == before)
            #expect(!before.contains(shared))
            // A person can still turn it on.
            try env.turn(shared, on: true)
            #expect(env.accounts(of: try env.addTask()).contains(shared))
        }
    }

    @Test("A connection that is off is still off after the pass")
    func offStaysOff() throws {
        try Fixture.run { env in
            let first = try env.add("First"), second = try env.add("Second")
            try env.turn(second, on: false)
            _ = try PluginActivationMigration.migrate(modelContext: env.context, packages: [env.package])
            #expect(env.accounts(of: try env.addTask()) == [first])
        }
    }

    @Test("A shared account from before activations is still bound where its plugin was on", arguments: [false, true])
    func oldRowsMoveAsBefore(isListed: Bool) throws {
        try Fixture.run { env in
            // As its definition signs in: an account that does it another way
            // stays bound and waits for the person to reconnect it.
            let spec = env.package.connectors[0]
            let account = Connector(name: "Old", serviceType: spec.serviceType, baseURL: "https://old.example.org", authMethod: spec.authMethod)
            account.isGlobal = true
            CapabilityResourceOrigin.stamp(account, package: env.package, componentID: env.component)
            env.context.insert(account)
            env.workspace.legacyEnabledCapabilityIDs = [env.package.id]
            env.workspace.legacyInstalledPluginIDs = [env.package.id]
            env.workspace.legacyInstalledPluginVersions = [env.package.version]
            if isListed { WorkspaceCapabilityActivation.mutate(env.workspace) { $0.enableGlobalConnector(account.id.uuidString) } }
            try env.context.save()
            let report = try PluginActivationMigration.migrate(modelContext: env.context, packages: [env.package])
            #expect(report.accountsBound == 1)
            #expect(env.accounts(of: try env.addTask()) == [account.id])
            #expect(!PluginActivationMigration.needsMigration(modelContext: env.context, packages: [env.package]))
        }
    }
}
