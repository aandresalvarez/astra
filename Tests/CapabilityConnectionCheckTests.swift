import Foundation
import Testing
import ASTRACore
import ASTRAModels
@testable import ASTRAPersistence
@testable import ASTRA

@MainActor
@Suite("Checking a connection")
struct CapabilityConnectionCheckTests {
    private struct Answer: ConnectorHTTPTransport {
        /// The status codes, one per request; nil: no answer.
        let codes: [Int?]
        let asked = Counter()

        func data(for request: URLRequest) async throws -> (Data, URLResponse) {
            let index = asked.next()
            guard let code = codes[min(index, codes.count - 1)] else { throw URLError(.timedOut) }
            let response = HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: nil, headerFields: nil)!
            return (Data("{}".utf8), response)
        }
    }

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        var count: Int { lock.lock(); defer { lock.unlock() }; return value }
        func next() -> Int { lock.lock(); defer { lock.unlock() }; value += 1; return value - 1 }
    }

    /// Refuses to read, as another build's keychain item does.
    private final class ClosedStore: SecretStore {
        func load(key: String, entityID: String) -> String? { nil }
        func save(key: String, value: String, entityID: String, label: String?) -> Bool { false }
        func delete(key: String, entityID: String) -> Bool { false }
        func deleteAll(entityID: String) {}
        func exists(key: String, entityID: String) -> Bool { false }
        func read(key: String, entityID: String) -> SecretReadOutcome { .unavailable }
    }

    private func record(address: String = "https://tracker.test", keys: [String] = ["TRACKER_TOKEN"]) -> PluginAccountRecord {
        let account = Connector(name: "Tracker", serviceType: "tracker", baseURL: address, authMethod: "bearer")
        account.credentialKeys = keys
        account.credentialValues = keys.map { _ in "" }
        account.credentialNamespaceID = UUID()
        return PluginAccountRecord(account)
    }

    private func store(for record: PluginAccountRecord, keys: [String] = ["TRACKER_TOKEN"]) throws -> MockSecretStore {
        let store = MockSecretStore()
        for key in keys {
            _ = store.save(key: key, value: "secret-value", entityID: KeychainSecretStore.connectorEntityID(for: try #require(record.credentialNamespaceID)), label: nil)
        }
        return store
    }

    @Test("Says what the service answered", arguments: [
        ([200], CapabilityConnectionCheck.Result.works), ([401], .keyRefused), ([403], .keyRefused),
        ([500], .serviceError), ([nil], .noAnswer)
    ] as [([Int?], CapabilityConnectionCheck.Result)])
    func classifiesTheAnswer(codes: [Int?], expected: CapabilityConnectionCheck.Result) async throws {
        let record = record()
        let check = await CapabilityConnectionChecker.check(record, store: try store(for: record), transport: Answer(codes: codes))
        #expect(check.result == expected)
        #expect(!check.sentence.contains("tracker.test") && !check.sentence.contains("secret-value"))
    }

    @Test("A refused page after an accepted key is no refused key")
    func aClosedPageIsNoRefusedKey() async throws {
        let transport = ConnectionCheckTransport(Answer(codes: [200, 403]))
        let request = URLRequest(url: try #require(URL(string: "https://tracker.test")))
        _ = try await transport.data(for: request)
        _ = try await transport.data(for: request)
        #expect(transport.failure == .serviceError)
    }

    @Test("Nothing is sent without a key, without a usable address, or to an example's site")
    func doesNotAskInVain() async throws {
        let transport = Answer(codes: [200])
        let good = record()
        #expect(await CapabilityConnectionChecker.check(good, store: MockSecretStore(), transport: transport).result == .keyMissing)
        #expect(await CapabilityConnectionChecker.check(good, store: ClosedStore(), transport: transport).result == .keyUnreadable)
        let example = record(address: "https://yourcompany.example.com")
        #expect(await CapabilityConnectionChecker.check(example, store: try store(for: example), transport: transport).result == .addressProblem)
        let none = record(address: "")
        #expect(await CapabilityConnectionChecker.check(none, store: try store(for: none), transport: transport).result == .notCheckable)
        #expect(transport.asked.count == 0)
    }

    @Test("A setting that is kept as a key and is empty is not a missing key")
    func optionalKeysMayBeEmpty() async throws {
        let record = record(keys: ["TRACKER_TOKEN", "TRACKER_NOTE"])
        let check = await CapabilityConnectionChecker.check(record, optionalKeys: ["TRACKER_NOTE"], store: try store(for: record), transport: Answer(codes: [200]))
        #expect(check.works)
    }

    @Test("The store keeps the answer between launches, forgets on request, and holds no key and no address")
    func storeKeepsOnlyTheAnswer() throws {
        let defaults = InMemoryDefaults([:])
        let id = UUID(), other = UUID()
        let store = CapabilityConnectionCheckStore(defaults: defaults)
        let check = CapabilityConnectionCheck(result: .keyRefused, date: Date(timeIntervalSinceReferenceDate: 1000))
        store.remember(check, of: id)
        store.remember(.init(result: .works, date: Date()), of: other)
        #expect(CapabilityConnectionCheckStore(defaults: defaults).check(of: id) == check)
        let saved = try #require(defaults.data(forKey: CapabilityConnectionCheckStore.defaultsKey))
        let object = try #require(try JSONSerialization.jsonObject(with: saved) as? [String: [String: Any]])
        #expect(object[id.uuidString].map { Set($0.keys) } == ["result", "date"])
        store.forget(id)
        #expect(CapabilityConnectionCheckStore(defaults: defaults).check(of: id) == nil)
        #expect(CapabilityConnectionCheckStore(defaults: defaults).check(of: other)?.works == true)
    }

    @Test("The store keeps the newest answers only")
    func storeIsBounded() {
        let store = CapabilityConnectionCheckStore(defaults: InMemoryDefaults([:]))
        let oldest = UUID()
        store.remember(.init(result: .works, date: Date(timeIntervalSinceReferenceDate: 0)), of: oldest)
        for second in 1...CapabilityConnectionCheckStore.limit {
            store.remember(.init(result: .works, date: Date(timeIntervalSinceReferenceDate: Double(second))), of: UUID())
        }
        #expect(store.all().count == CapabilityConnectionCheckStore.limit)
        #expect(store.check(of: oldest) == nil)
    }

    @Test("Only what may be shown is read: the e-mail, never the token")
    func identifiersNeverHoldASecret() throws {
        let record = record(keys: ["JIRA_EMAIL", "JIRA_API_TOKEN"])
        let store = try store(for: record, keys: ["JIRA_EMAIL", "JIRA_API_TOKEN"])
        let read = CapabilityConnectionIdentifiers.read(.init(record.makeAccount()), store: store)
        #expect(read.values == ["JIRA_EMAIL": "secret-value"])
        #expect(read.unreadable.isEmpty)
    }

    @Test("An e-mail that the Keychain keeps for itself is not the same as none")
    func unreadableIdentifier() throws {
        let record = record(keys: ["JIRA_EMAIL", "JIRA_API_TOKEN"])
        var read = CapabilityConnectionIdentifiers.read(.init(record.makeAccount()), store: ClosedStore())
        #expect(read.values.isEmpty)
        #expect(read.unreadable == ["JIRA_EMAIL"])
        #expect(CapabilityConnectionIdentifiers.read(.init(record.makeAccount()), store: MockSecretStore()) == .init())

        read.saved("you@example.org", forKey: "JIRA_EMAIL")
        #expect(read.values == ["JIRA_EMAIL": "you@example.org"])
        #expect(read.unreadable.isEmpty)
    }
}
