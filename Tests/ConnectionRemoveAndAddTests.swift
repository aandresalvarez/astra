import Foundation
import SwiftData
import Testing
import ASTRACore
import ASTRAModels
@testable import ASTRAPersistence
@testable import ASTRA

/// A capability removed and added again has the connections it had.
@MainActor
@Suite("Connections of a capability that is removed and added again", .serialized)
struct ConnectionRemoveAndAddTests {
    private typealias Fixture = CapabilityConnectionFixture

    @Test("One that was off comes back off, under its capability and with its key")
    func anOffOneComesBackOff() throws {
        try Fixture.run { env in
            let first = try env.add("First"), second = try env.add("Second")
            try env.turn(second, on: false)

            _ = try env.service.remove(env.package, modelContext: env.context)
            let task = try env.addTask()
            #expect(!env.accounts(of: task).contains(second))
            #expect(try env.account(second).originPackageID == nil)
            try env.addBack()

            let account = try env.account(second)
            #expect(account.originPackageID == env.package.id && account.originComponentID == env.component)
            #expect(account.currentCredentialValue(forKey: "JIRA_API_TOKEN") == "second-token")
            #expect(ConnectionSwitch.isOff(second, in: env.workspace))
            #expect(env.accounts(of: task) == [first])
            #expect(try env.context.fetchCount(FetchDescriptor<Connector>()) == 2)

            try env.turn(second, on: true)
            #expect(env.accounts(of: task) == [first, second])
        }
    }

    @Test("A shared one comes back in each workspace, on or off as it was there, with its key")
    func aSharedOneComesBackAsItWasInEachWorkspace() throws {
        try Fixture.run { env in
            let first = try env.add("First"), second = try env.add("Second"), third = try env.add("Third")
            let other = try env.addWorkspace("Other")
            for id in [second, third] { try env.turn(id, on: true, in: other) }
            try env.turn(second, on: false)
            try env.turn(third, on: false, in: other)
            let here = try env.addTask(), there = try env.addTask(in: other)
            try #require(env.accounts(of: here) == [first, third] && env.accounts(of: there) == [second])

            _ = try env.service.remove(env.package, modelContext: env.context)
            #expect(env.accounts(of: here).isDisjoint(with: [second, third]))
            #expect(env.accounts(of: there).isEmpty)

            try env.addBack()
            #expect(env.accounts(of: here) == [first, third])
            #expect(ConnectionSwitch.isOff(second, in: env.workspace))
            #expect(env.accounts(of: there).isEmpty)
            try env.addBack(in: other)
            #expect(env.accounts(of: there) == [second])
            #expect(ConnectionSwitch.isOff(third, in: other))
            for (id, token) in [(second, "second-token"), (third, "third-token")] {
                let account = try env.account(id)
                #expect(account.isGlobal && account.originPackageID == env.package.id)
                #expect(account.currentCredentialValue(forKey: "JIRA_API_TOKEN") == token)
            }
            #expect(try env.context.fetchCount(FetchDescriptor<Connector>()) == 3)

            try env.turn(third, on: true, in: other)
            #expect(env.accounts(of: there) == [second, third])
        }
    }

    @Test("Removed while its only connection was off, it leaves that one off, for a run that waits too; added again it is on")
    func theLastOffOneStaysAway() throws {
        try Fixture.run { env in
            let only = try env.add("Only")
            let task = try env.addTask()
            let request = try env.submit(task)
            try env.turn(only, on: false)

            _ = try env.service.remove(env.package, modelContext: env.context)
            #expect(env.accounts(of: task).isEmpty)
            #expect(ConnectionSwitch.switchedOffAccountIDs(in: env.workspace) == [only])
            #expect(env.accounts(of: try env.launch(request, of: task)).isEmpty)

            try env.addBack()
            #expect(env.accounts(of: task) == [only])
            #expect(ConnectionSwitch.switchedOffAccountIDs(in: env.workspace).isEmpty)
            #expect(try env.account(only).currentCredentialValue(forKey: "JIRA_API_TOKEN") == "only-token")
            #expect(try env.context.fetchCount(FetchDescriptor<Connector>()) == 1)
        }
    }

    @Test("One the capability used but did not create comes back without its stamp")
    func aJoinedOneIsNotStamped() throws {
        try Fixture.run { env in
            let first = try env.add("First")
            let joined = Connector(name: "Joined", serviceType: "jira", baseURL: "https://joined.example.org", authMethod: "none")
            joined.isGlobal = true
            env.context.insert(joined)
            WorkspaceCapabilityActivation.bind(joined, toComponent: env.component, of: try #require(env.activation()))
            try env.context.save()
            let id = joined.id
            try env.turn(id, on: false)

            _ = try env.service.remove(env.package, modelContext: env.context)
            try env.addBack()

            let account = try env.account(id)
            #expect(account.originPackageID == nil)
            #expect(ConnectionSwitch.boundAccountIDs(on: try #require(env.activation())) == [first, id])
            #expect(ConnectionSwitch.isOff(id, in: env.workspace))
        }
    }

    @Test("One the person turned on by itself after the removal is on")
    func turnedOnSinceIsOn() throws {
        try Fixture.run { env in
            let first = try env.add("First"), second = try env.add("Second")
            try env.turn(second, on: false)
            _ = try env.service.remove(env.package, modelContext: env.context)
            CapabilitySharing.enableShared(try env.account(second), in: env.workspace)
            try env.context.save()
            let task = try env.addTask()
            try #require(env.accounts(of: task) == [first, second])
            try env.addBack()
            #expect(env.accounts(of: task) == [first, second])
        }
    }
}
