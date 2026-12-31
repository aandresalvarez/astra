import Foundation
import SwiftData
import Testing
import ASTRACore
import ASTRAModels
@testable import ASTRAPersistence
@testable import ASTRA

/// One connection in several workspaces, and what a failed save leaves.
@MainActor
@Suite("A connection used in several workspaces", .serialized)
struct ConnectionSharingTests {
    private typealias Fixture = CapabilityConnectionFixture
    private enum TestFailure: Error { case save }

    @Test("Turned on in a second workspace it is shared, with its keys, and it outlives the first workspace")
    func outlivesItsFirstWorkspace() throws {
        try Fixture.run { env in
            let id = try env.add("First", projects: "ALL")
            let other = try env.addWorkspace("Other")
            try env.turn(id, on: true, in: other)

            let account = try env.account(id)
            #expect(account.isGlobal && account.workspace == nil)
            #expect(account.currentCredentialValue(forKey: "JIRA_API_TOKEN") == "first-token")
            #expect(env.accounts(of: try env.addTask()) == [id])
            #expect(env.accounts(of: try env.addTask(in: other)) == [id])

            env.context.delete(env.workspace)
            try env.context.save()

            let kept = try env.account(id)
            #expect(kept.currentCredentialValue(forKey: "JIRA_API_TOKEN") == "first-token")
            #expect(env.accounts(of: try env.addTask(in: other)) == [id])
        }
    }

    @Test("Used elsewhere, a connection its first workspace does not use is not turned on there")
    func sharingDoesNotTurnItOnAtItsOwner() throws {
        try Fixture.run { env in
            let id = try env.add("First"), second = try env.add("Second")
            WorkspaceCapabilityActivation.unbind(try env.account(id), from: try #require(env.activation()))
            try env.context.save()
            let task = try env.addTask()
            try #require(env.accounts(of: task) == [second])
            let other = try env.addWorkspace("Other")
            try env.turn(id, on: true, in: other)
            #expect(env.accounts(of: task) == [second])
            #expect(env.accounts(of: try env.addTask(in: other)) == [id])
        }
    }

    @Test("A connection of one workspace goes with it")
    func anUnsharedOneGoesWithItsWorkspace() throws {
        try Fixture.run { env in
            let id = try env.add("First")
            env.context.delete(env.workspace)
            try env.context.save()
            #expect(throws: CapabilityConnectionError.gone) { try env.account(id) }
        }
    }

    @Test("A turn-on that is not saved leaves both workspaces and the connection as they were")
    func failedTurnOnLeavesNothing() throws {
        try Fixture.run { env in
            let id = try env.add("First")
            let other = try env.addWorkspace("Other")
            _ = try env.add("Second", to: other)
            let account = try env.account(id)
            let namespace = account.credentialNamespaceID
            let before = [env.workspace, other].map(WorkspaceCapabilityActivation.snapshot)

            #expect(throws: (any Error).self) {
                try PluginOperations.turnOnConnection(id, of: env.package, in: other, modelContext: env.context,
                    persist: { _, _ in throw TestFailure.save })
            }

            #expect(!account.isGlobal && account.credentialNamespaceID == namespace)
            #expect(env.workspace.connectors.contains { $0.id == id })
            #expect([env.workspace, other].map(WorkspaceCapabilityActivation.snapshot) == before)
            #expect(!env.context.hasChanges)
            #expect(account.currentCredentialValue(forKey: "JIRA_API_TOKEN") == "first-token")
            #expect(env.accounts(of: try env.addTask()) == [id])
            #expect(env.accounts(of: try env.addTask(in: other)).count == 1)
        }
    }

    @Test("A turn-off that is not saved leaves it on")
    func failedTurnOffLeavesItOn() throws {
        try Fixture.run { env in
            let first = try env.add("First"), second = try env.add("Second")
            let before = WorkspaceCapabilityActivation.snapshot(env.workspace)
            #expect(throws: (any Error).self) {
                try PluginOperations.turnOffConnection(first, of: env.package, in: env.workspace, modelContext: env.context,
                    persist: { _, _ in throw TestFailure.save })
            }
            #expect(WorkspaceCapabilityActivation.snapshot(env.workspace) == before)
            #expect(!env.context.hasChanges)
            #expect(env.accounts(of: try env.addTask()) == [first, second])
        }
    }

    @Test("A new connection that is not saved leaves no row and no key")
    func failedAddLeavesNothing() throws {
        try Fixture.run { env in
            let first = try env.add("First")
            let new = try PluginOperations.NewConnection(env.draft("Second"), package: env.package, componentID: env.component)
            #expect(throws: (any Error).self) {
                try PluginOperations.addConnection(new, in: env.workspace, modelContext: env.context, persist: { _, _ in throw TestFailure.save })
            }
            #expect(!env.context.hasChanges)
            #expect(throws: CapabilityConnectionError.gone) { try env.account(new.id) }
            #expect(env.service.connections(of: env.package, in: env.workspace).map(\.name) == ["First"])
            #expect(env.workspace.connectors.map(\.id) == [first])
            #expect(env.accounts(of: try env.addTask()) == [first])
        }
    }

    @Test("A connection whose key is refused leaves nothing for pages or tasks", arguments: [true, false])
    func refusedKeyLeavesNothing(capabilityIsOn: Bool) throws {
        try Fixture.run(edit: {
            $0.connectors[0].credentialHints[1].format = .init(pattern: "[a-z-]+-token", expectation: "a sample token")
        }) { env in
            let saved: [UUID] = capabilityIsOn ? [try env.add("First")] : []
            var draft = env.draft("Second")
            draft.values["JIRA_API_TOKEN"] = "WRONG"
            #expect(throws: (any Error).self) {
                try env.service.addConnection(draft, of: env.package, component: env.component, in: env.workspace,
                    modelContext: env.context, approvalStore: env.approvals)
            }
            #expect(!env.context.hasChanges)
            #expect(env.workspace.connectors.map(\.id) == saved)
            #expect(env.service.connections(of: env.package, in: env.workspace).map(\.id) == saved)
            #expect(env.accounts(of: try env.addTask()) == Set(saved))
            #expect(try env.context.fetchCount(FetchDescriptor<Connector>()) == saved.count)
        }
    }

    @Test("Someone's other unsaved edits are neither saved nor lost by a switch")
    func otherEditsAreLeftAlone() throws {
        try Fixture.run { env in
            let first = try env.add("First"), second = try env.add("Second")
            let task = try env.addTask()
            task.title = "Unsaved title"
            try env.turn(second, on: false)
            #expect(task.title == "Unsaved title")
            #expect(try ModelContext(env.context.container).fetch(FetchDescriptor<AgentTask>()).first?.title != "Unsaved title")
            #expect(env.accounts(of: task) == [first])
        }
    }

    @Test("Removing the last connection of a capability turns it off there, and only there")
    func removalTurnsOffWhatItEmpties() throws {
        try Fixture.run { env in
            let id = try env.add("First")
            let other = try env.addWorkspace("Other")
            try env.turn(id, on: true, in: other)
            let second = try env.add("Second", to: other)
            let scope = try env.service.removalScope(of: id, modelContext: env.context)
            #expect(Set(scope.workspaces.map(\.name)) == [env.workspace.name, "Other"])
            try env.service.removeConnection(id, confirmedScope: scope, modelContext: env.context)
            #expect(env.activation()?.isEnabled != true)
            #expect(env.activation(in: other)?.isEnabled == true)
            #expect(env.accounts(of: try env.addTask(in: other)) == [second])
        }
    }
}
