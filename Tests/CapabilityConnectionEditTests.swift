import Foundation
import SwiftData
import Testing
import ASTRACore
import ASTRAModels
@testable import ASTRAPersistence
@testable import ASTRA

/// A connection's own page: a new one, its name, address, keys and settings.
@MainActor
@Suite("Editing a connection", .serialized)
struct CapabilityConnectionEditTests {
    private typealias Fixture = CapabilityConnectionFixture

    @Test("The fields of a new connection come from the definition")
    func fieldsFollowTheDefinition() throws {
        let shipped = try #require(PluginCatalog.builtInPackages.first { $0.id == "jira-workflow" })
        let kind = try #require(CapabilityConnectionFields.kinds(of: shipped).first)
        #expect(kind.fields.map(\.key) == [CapabilityConnectionFields.addressKey, "JIRA_EMAIL", "JIRA_API_TOKEN", "JIRA_PROJECTS"])
        #expect(kind.fields.map(\.kind) == [.address, .identifier, .secret, .setting])
        #expect(kind.fields.map(\.label).dropFirst() == ["Email", "API token", "Projects"])
        #expect(kind.fields.last?.isRequired == false && kind.fields.last?.isList == true)
        // The address of the definition is an example, not a default.
        #expect(kind.defaultAddress.isEmpty && kind.takesProjects)
        // Another author's setting is kept with the keys, and may be empty.
        let other = try #require(CapabilityConnectionFields.kinds(of: Fixture.definition(id: "fields")).first)
        #expect(other.fields.map(\.kind) == [.address, .identifier, .secret, .secret])
        #expect(other.fields.last?.isRequired == false && !other.takesProjects)
    }

    @Test("A new connection has its keys, its settings and its switch after one call")
    func addMakesItWhole() throws {
        try Fixture.run(shipped: true) { env in
            let id = try env.add("First", projects: "OPS")
            let account = try env.account(id)
            #expect(account.name == "First" && account.baseURL == "https://first.example.org")
            #expect(account.currentCredentialValue(forKey: "JIRA_EMAIL") == "first@example.org")
            #expect(account.currentCredentialValue(forKey: "JIRA_API_TOKEN") == "first-token")
            #expect(account.configValue("JIRA_PROJECTS") == "OPS")
            #expect(!account.credentialValues.contains { $0.contains("token") })
            #expect(env.activation()?.isEnabled == true)
            let here = env.service.connections(of: env.package, in: env.workspace)
            #expect(here.map(\.id) == [id] && here.allSatisfy { $0.isOn && $0.isDefault })
        }
    }

    @Test("A draft with a gap is refused with a plain reason, before anything is written")
    func incompleteDraftsAreRefused() throws {
        try Fixture.run { env in
            _ = try env.add("First")
            // Plain values: the compiler fails on an inout closure that captures.
            @MainActor func refusal(name: String = "Second", address: String? = nil, token: String? = nil) -> CapabilityConnectionError? {
                var draft = env.draft("Second")
                draft.name = name
                if let address { draft.address = address }
                if let token { draft.values["JIRA_API_TOKEN"] = token }
                do {
                    _ = try env.service.addConnection(draft, of: env.package, component: env.component, in: env.workspace,
                        modelContext: env.context, approvalStore: env.approvals)
                    return nil
                } catch { return error as? CapabilityConnectionError }
            }
            #expect(refusal(name: "  ") == .emptyName)
            #expect(refusal(name: "First") == .nameTaken(workspace: env.workspace.name))
            #expect(refusal(token: " ") == .missingField(label: "API token"))
            #expect(refusal(address: "") == .missingField(label: "Address"))
            if case .badAddress = refusal(address: "http://second.example.org") {} else { Issue.record("A key may not go over http") }
            if case .badAddress = refusal(address: env.package.connectors[0].baseURL) {} else { Issue.record("The example is no address") }
            #expect(env.service.connections(of: env.package, in: env.workspace).map(\.name) == ["First"])
            #expect(!env.context.hasChanges)
        }
    }

    @Test("A new name is the name in every workspace")
    func renameIsForEveryWorkspace() throws {
        try Fixture.run { env in
            let id = try env.add("First")
            let other = try env.addWorkspace("Other")
            _ = try env.add("Taken", to: other)
            try env.turn(id, on: true, in: other)
            try env.turn(id, on: false, in: other)
            #expect(throws: CapabilityConnectionError.nameTaken(workspace: "Other")) {
                try env.service.rename(id, to: "Taken", modelContext: env.context)
            }
            try env.service.rename(id, to: "  Renamed ", modelContext: env.context)
            for workspace in [env.workspace, other] {
                #expect(env.service.connections(of: env.package, in: workspace).first { $0.id == id }?.name == "Renamed")
            }
            // Its switches are where they were.
            #expect(!ConnectionSwitch.onAccountIDs(in: other).contains(id))
            #expect(ConnectionSwitch.onAccountIDs(in: env.workspace).contains(id))
        }
    }

    @Test("A new address keeps the keys, also those an old account kept under its address")
    func addressKeepsTheKeys() throws {
        try Fixture.run { env in
            let id = try env.add("First")
            let account = try env.account(id)
            try env.service.setAddress("https://moved.example.org", of: id, modelContext: env.context)
            #expect(account.baseURL == "https://moved.example.org")
            #expect(account.currentCredentialValue(forKey: "JIRA_API_TOKEN") == "first-token")

            let old = Connector(name: "Old", serviceType: "jira", baseURL: "https://old.example.org", authMethod: "basic")
            old.workspace = env.workspace
            old.credentialKeys = ["JIRA_API_TOKEN"]
            old.credentialValues = [""]
            CapabilityResourceOrigin.stamp(old, package: env.package, componentID: env.component)
            env.context.insert(old)
            let slot = try #require(KeychainSecretStore.connectorEntityIDs(for: old).last)
            try #require(AstraSecureKeychainStore.save(service: slot, account: "JIRA_API_TOKEN", value: "old-token", label: nil))
            try env.context.save()
            try env.service.setAddress("https://new.example.org", of: old.id, modelContext: env.context)
            #expect(old.credentialNamespaceID != nil)
            #expect(old.currentCredentialValue(forKey: "JIRA_API_TOKEN") == "old-token")
        }
    }

    @Test("An address a key may not be sent to changes nothing")
    func badAddressIsRefused() throws {
        try Fixture.run { env in
            let id = try env.add("First")
            for address in ["", "first", "http://first.example.org"] {
                #expect(throws: CapabilityConnectionError.self) { try env.service.setAddress(address, of: id, modelContext: env.context) }
            }
            #expect(try env.account(id).baseURL == "https://first.example.org")
            #expect(!env.context.hasChanges)
        }
    }

    @Test("New keys replace the old ones; a key it does not have, or an empty one, replaces none")
    func keysAreReplacedTogether() throws {
        try Fixture.run { env in
            let id = try env.add("First")
            let account = try env.account(id)
            try env.service.saveKeys(["JIRA_API_TOKEN": "new-token"], of: id, modelContext: env.context)
            #expect(account.currentCredentialValue(forKey: "JIRA_API_TOKEN") == "new-token")
            #expect(account.currentCredentialValue(forKey: "JIRA_EMAIL") == "first@example.org")
            #expect(throws: CapabilityConnectionError.notOfThisCapability) {
                try env.service.saveKeys(["OTHER_KEY": "x"], of: id, modelContext: env.context)
            }
            #expect(throws: CapabilityConnectionError.missingField(label: "Email")) {
                try env.service.saveKeys(["JIRA_EMAIL": " ", "JIRA_API_TOKEN": "third-token"], of: id, modelContext: env.context)
            }
            #expect(account.currentCredentialValue(forKey: "JIRA_API_TOKEN") == "new-token")
        }
    }

    @Test("Only a plain setting it has can be set")
    func settings() throws {
        try Fixture.run(shipped: true) { env in
            let id = try env.add("First")
            try env.service.setConnectionSetting(" OPS ", forKey: "JIRA_PROJECTS", of: id, modelContext: env.context)
            #expect(try env.account(id).configValue("JIRA_PROJECTS") == "OPS")
            #expect(throws: CapabilityConnectionError.notOfThisCapability) {
                try env.service.setConnectionSetting("x", forKey: "JIRA_API_TOKEN", of: id, modelContext: env.context)
            }
        }
    }

    @Test("A shared skill, tool or connection a person made has a switch; one of the workspace has none")
    func ownThings() throws {
        try Fixture.run { env in
            let shared = Connector(name: "Shared", serviceType: "custom", baseURL: "https://api.example.org", authMethod: "none")
            shared.isGlobal = true
            let own = Connector(name: "Own", serviceType: "custom", baseURL: "https://own.example.org", authMethod: "none")
            own.workspace = env.workspace
            [shared, own].forEach(env.context.insert)
            try env.context.save()
            let task = try env.addTask()
            try #require(env.accounts(of: task) == [own.id])
            try env.service.setOwn(.connector, id: shared.id, on: true, in: env.workspace, modelContext: env.context)
            #expect(env.accounts(of: task) == [own.id, shared.id])
            try env.service.setOwn(.connector, id: shared.id, on: false, in: env.workspace, modelContext: env.context)
            #expect(env.accounts(of: task) == [own.id])
            #expect(throws: CapabilityConnectionError.cannotTurnOff) {
                try env.service.setOwn(.connector, id: own.id, on: false, in: env.workspace, modelContext: env.context)
            }
        }
    }

    @Test("Only a change that may be saved says so")
    func mayBeSaved() {
        #expect(CapabilityCatalogActionService.mayBeSaved(PluginOperationProblem.savedRecoveryPending(UUID())))
        #expect(CapabilityCatalogActionService.mayBeSaved(PluginOperationProblem.commitUncertain(UUID())))
        #expect(CapabilityCatalogActionService.mayBeSaved(CapabilityActivationDisabler.Problem.commitUncertain(UUID())))
        #expect(!CapabilityCatalogActionService.mayBeSaved(PluginOperations.OperationError.saveFailed))
        #expect(!CapabilityCatalogActionService.mayBeSaved(CapabilityConnectionError.finishFirst))
        #expect(CapabilityCatalogActionService.message(for: CapabilityConnectionError.missingField(label: "Email")) == "Fill in Email.")
    }
}
