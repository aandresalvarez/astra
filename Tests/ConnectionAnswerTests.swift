import Foundation
import SwiftData
import Testing
import ASTRACore
import ASTRAModels
@testable import ASTRAPersistence
@testable import ASTRA

/// What the pages believe about a connection after its key, its address or its
/// definition changed.
@MainActor
@Suite("An answer about a connection counts only while it is about the same one")
struct ConnectionAnswerTests {
    private typealias Fixture = CapabilityConnectionFixture
    private static var retained: [ModelContainer] = []

    @MainActor
    private struct Saved {
        let context: ModelContext
        let accounts: [Connector]
        let checks = CapabilityConnectionCheckStore(defaults: InMemoryDefaults([:]))
    }

    private static func saved(_ names: String...) throws -> Saved {
        let container = try ModelContainer(
            for: ASTRASchema.current, configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        retained.append(container)
        let accounts = names.map { name in
            let account = Connector(
                name: name, serviceType: "tracker", baseURL: "https://\(name.lowercased()).example.org", authMethod: "bearer"
            )
            account.credentialNamespaceID = UUID()
            container.mainContext.insert(account)
            return account
        }
        try container.mainContext.save()
        return Saved(context: container.mainContext, accounts: accounts)
    }

    private static func ask(
        _ env: Saved, _ result: CapabilityConnectionCheck.Result, meanwhile: @escaping @MainActor (Connector) -> Void = { _ in }
    ) async -> CapabilityConnectionAnswer {
        let id = env.accounts[0].id, container = env.context.container
        return await CapabilityCatalogActionService().askConnection(id, modelContext: env.context, checks: env.checks) { _, _ in
            await MainActor.run {
                if let account = try? PluginOperations.account(id, in: container.mainContext) { meanwhile(account) }
            }
            return CapabilityConnectionCheck(result: result, date: Date(timeIntervalSinceReferenceDate: 100))
        }
    }

    @Test("An answer about the key that is there is kept, and says whether the key needs the person")
    func current() async throws {
        for (result, needsKey) in [(.works, false), (.keyRefused, true), (.keyMissing, true), (.noAnswer, nil)]
            as [(CapabilityConnectionCheck.Result, Bool?)] {
            let env = try Self.saved("Tracker")
            let answer = await Self.ask(env, result)
            #expect(answer.isCurrent)
            #expect(answer.needsKey == needsKey, "\(result)")
            #expect(env.checks.check(of: env.accounts[0].id)?.result == result)
        }
    }

    @Test("A late answer about an older key or address is not kept, and says nothing about the new one")
    func late() async throws {
        let changes: [@MainActor (Connector) -> Void] = [
            { $0.credentialNamespaceID = UUID() }, { $0.baseURL = "https://other.example.org" }
        ]
        for change in changes {
            for result in [CapabilityConnectionCheck.Result.works, .keyRefused] {
                let env = try Self.saved("Tracker")
                let answer = await Self.ask(env, result, meanwhile: change)
                #expect(!answer.isCurrent)
                #expect(answer.needsKey == nil)
                #expect(env.checks.all().isEmpty)
            }
        }
    }

    @Test("After another editor was open, a check of what it changed is forgotten, and the others stay")
    func editor() async throws {
        let env = try Self.saved("Address", "Key", "Same", "Gone")
        let date = Date(timeIntervalSinceReferenceDate: 100)
        for account in env.accounts {
            let subject = CapabilityConnectionCheck.subject(of: account)
            env.checks.remember(.init(result: .works, date: date, subject: subject), of: account.id)
        }
        let ids = env.accounts.map(\.id)
        env.accounts[0].baseURL = "https://moved.example.org"
        env.accounts[1].credentialNamespaceID = UUID()
        env.accounts[2].name = "Another name"
        env.context.delete(env.accounts[3])
        try env.context.save()

        CapabilityCatalogActionService().editorClosed(modelContext: env.context, checks: env.checks)
        #expect(ids.map { env.checks.check(of: $0) != nil } == [false, false, true, false])
    }

    @Test("A check is kept without the address it was about")
    func digest() {
        let namespace = UUID()
        let subject = CapabilityConnectionCheck.subject(address: "https://tracker.example.org", keys: namespace)
        #expect(!subject.contains("tracker") && !subject.contains(namespace.uuidString.lowercased()))
        #expect(subject == CapabilityConnectionCheck.subject(address: " https://tracker.example.org ", keys: namespace))
        #expect(subject != CapabilityConnectionCheck.subject(address: "https://tracker.example.org", keys: nil))
    }

    // MARK: Values that are not required

    @Test("A value that the definition does not require can be emptied, alone, and set again")
    func optionalValue() throws {
        try Fixture.run { env in
            let id = try env.add("First", projects: "ENG")
            let account = try env.account(id)
            @MainActor func save(_ values: [String: String]) throws {
                try env.service.saveKeys(values, of: id, modelContext: env.context)
            }
            #expect(account.currentCredentialValue(forKey: "JIRA_PROJECTS") == "ENG")
            #expect(throws: CapabilityConnectionError.self) { try save(["JIRA_PROJECTS": "", "JIRA_API_TOKEN": "new-token"]) }
            #expect(account.currentCredentialValue(forKey: "JIRA_API_TOKEN") == "first-token")

            try save(["JIRA_PROJECTS": " "])
            #expect(account.currentCredentialValue(forKey: "JIRA_PROJECTS") == nil)
            #expect(account.currentCredentialValue(forKey: "JIRA_API_TOKEN") == "first-token")
            try save(["JIRA_PROJECTS": ""])

            try save(["JIRA_PROJECTS": "OPS"])
            #expect(account.currentCredentialValue(forKey: "JIRA_PROJECTS") == "OPS")
            #expect(throws: CapabilityConnectionError.missingField(label: "Email")) { try save(["JIRA_EMAIL": ""]) }
        }
    }

    // MARK: What a removal takes with it

    @Test("Before a removal it is known what goes off, and whether there are keys")
    func removalEffects() throws {
        try Fixture.run { env in
            let first = try env.add("First")
            let effects = try env.service.removalEffects(of: first, modelContext: env.context)
            #expect(effects.turnsOff == [env.package.id: [env.workspace.name]])
            #expect(effects.hasKeys)

            try env.add("Second")
            #expect(try env.service.removalEffects(of: first, modelContext: env.context).turnsOff.isEmpty)

            let plain = Connector(name: "Cloud", serviceType: "gcp", baseURL: "", authMethod: "none")
            env.context.insert(plain)
            try env.context.save()
            #expect(try !env.service.removalEffects(of: plain.id, modelContext: env.context).hasKeys)
        }
    }
}
