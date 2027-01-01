import CryptoKit
import Foundation
import ASTRACore
import ASTRAModels
import ASTRAPersistence

/// What the last check of a connection found, and when. It is kept between
/// launches, so it holds no key, no address and no text from the service.
struct CapabilityConnectionCheck: Equatable, Codable, Sendable {
    enum Result: String, Codable, Sendable {
        case works
        case keyMissing
        /// The Keychain did not give the key to this copy of ASTRA.
        case keyUnreadable
        /// The service itself refused the key (HTTP 401 or 403).
        case keyRefused
        case noAnswer
        case serviceError
        case addressProblem
        /// Nothing to ask: no address, or a sign-in of its own.
        case notCheckable
    }

    let result: Result
    let date: Date
    /// The address and the place of the keys that it was about, as a digest.
    /// Other editors change them too, and then it says nothing any more.
    var subject: String?

    var works: Bool { result == .works }
    var needsKey: Bool { result == .keyMissing || result == .keyRefused }

    var sentence: String {
        switch result {
        case .works: "It works."
        case .keyMissing: "A key is missing."
        case .keyUnreadable: "ASTRA can't read the saved key. Unlock the Mac's keychain, or enter the key again."
        case .keyRefused: "The service did not accept the key."
        case .noAnswer: "The service did not answer. Check the address and your network."
        case .serviceError: "The service answered, but with an error."
        case .addressProblem: "The address can't be used. Check it."
        case .notCheckable: "ASTRA can't check this connection."
        }
    }
}

extension CapabilityConnectionCheck {
    static func subject(of account: Connector) -> String {
        subject(address: account.baseURL, keys: account.credentialNamespaceID)
    }

    /// Each change of a key gives the keys of an account a new place.
    static func subject(address: String, keys: UUID?) -> String {
        let text = [keys?.uuidString ?? "", address.trimmingCharacters(in: .whitespacesAndNewlines)].joined(separator: "\n")
        return SHA256.hash(data: Data(text.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
    }
}

/// What a check gave back, and whether the connection is still as it was when
/// the check began.
struct CapabilityConnectionAnswer: Equatable, Sendable {
    let check: CapabilityConnectionCheck
    let isCurrent: Bool

    /// Whether the key that is there now needs the person. Nil when the answer
    /// says nothing about it: it is about an older one, or none came.
    var needsKey: Bool? {
        isCurrent && (check.works || check.needsKey) ? check.needsKey : nil
    }
}

/// The last checks, by connection. A small store over `UserDefaults`: losing
/// it costs one press of "Check again".
@MainActor
final class CapabilityConnectionCheckStore {
    static let shared = CapabilityConnectionCheckStore()
    static let defaultsKey = "capabilityConnectionChecks.v1"
    /// Old ones go first. More connections than this is no normal use.
    static let limit = 200

    private let defaults: UserDefaults
    private var checks: [UUID: CapabilityConnectionCheck]?
    /// The directory shows a new check without reading the store again.
    var onChange: ((UUID, CapabilityConnectionCheck?) -> Void)?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func all() -> [UUID: CapabilityConnectionCheck] {
        if let checks { return checks }
        let saved = defaults.data(forKey: Self.defaultsKey)
            .flatMap { try? JSONDecoder().decode([String: CapabilityConnectionCheck].self, from: $0) } ?? [:]
        let read = Dictionary(saved.compactMap { key, value in UUID(uuidString: key).map { ($0, value) } }, uniquingKeysWith: { first, _ in first })
        checks = read
        return read
    }

    func check(of connection: UUID) -> CapabilityConnectionCheck? { all()[connection] }

    func remember(_ check: CapabilityConnectionCheck, of connection: UUID) {
        var checks = all()
        checks[connection] = check
        if checks.count > Self.limit {
            for (id, _) in checks.sorted(by: { $0.value.date < $1.value.date }).prefix(checks.count - Self.limit) { checks[id] = nil }
        }
        write(checks)
        onChange?(connection, check)
    }

    /// After a new address or a new key the last answer says nothing.
    func forget(_ connection: UUID) {
        var checks = all()
        guard checks.removeValue(forKey: connection) != nil else { return }
        write(checks)
        onChange?(connection, nil)
    }

    /// Keeps only what is still about the connections as they are now.
    func forgetOutdated(_ subjects: [UUID: String]) {
        for (id, check) in all() where check.subject == nil || check.subject != subjects[id] { forget(id) }
    }

    private func write(_ checks: [UUID: CapabilityConnectionCheck]) {
        self.checks = checks
        let saved = Dictionary(uniqueKeysWithValues: checks.map { ($0.key.uuidString, $0.value) })
        guard let data = try? JSONEncoder().encode(saved) else { return }
        defaults.set(data, forKey: Self.defaultsKey)
    }
}

/// Asks a connection's service whether it answers and takes the key. It
/// works on a copy of the account made of plain values, so the Keychain and
/// the network are both used away from the main actor.
enum CapabilityConnectionChecker {
    static func canCheck(serviceType: String, address: String) -> Bool {
        !address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && serviceType.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() != OutlookCredentialIdentity.serviceType
    }

    /// `optionalKeys`: what the definition keeps as a key though it only
    /// declared a setting. Empty, it is not a missing key.
    static func check(
        _ record: PluginAccountRecord, optionalKeys: Set<String> = [], store: SecretStore = KeychainSecretStore(),
        transport: any ConnectorHTTPTransport = URLSessionConnectorHTTPTransport(), now: @Sendable () -> Date = { Date() }
    ) async -> CapabilityConnectionCheck {
        func answer(_ result: CapabilityConnectionCheck.Result) -> CapabilityConnectionCheck { .init(result: result, date: now()) }
        guard canCheck(serviceType: record.serviceType, address: record.baseURL) else { return answer(.notCheckable) }
        // Never send a key to the site an example names.
        guard PluginConnectorFieldTrust.endpointProblem(record.baseURL) == nil,
              !ConnectorPreflightService.isPlaceholderBaseURL(record.baseURL) else { return answer(.addressProblem) }
        let copy = record.makeAccount()
        if record.authMethod != "none" {
            let status = PluginCredentialReadiness.load([.init(copy)], store: store).accounts[record.id]
            let optional = Set(optionalKeys.map(ConnectorCredentialKey.canonical))
            func isRequired(_ key: String) -> Bool { !optional.contains(ConnectorCredentialKey.canonical(key)) }
            // Unreadable comes first: a key that is there is not missing.
            if status?.unavailableKeys.contains(where: isRequired) == true { return answer(.keyUnreadable) }
            if status?.missingKeys.contains(where: isRequired) == true { return answer(.keyMissing) }
            let absent = Set((status?.missingKeys ?? []) + (status?.unavailableKeys ?? []))
            copy.credentialKeys = copy.credentialKeys.filter { !absent.contains($0) }
            copy.credentialValues = Array(repeating: "", count: copy.credentialKeys.count)
        }
        let recorder = ConnectionCheckTransport(transport)
        let (works, _) = await copy.testConnection(store: store, transport: recorder, source: "capabilities_check")
        return answer(works ? .works : recorder.failure)
    }
}

/// Notes how the service answered. The test itself returns only text for a
/// person who knows the service; the codes behind it say what to do next.
final class ConnectionCheckTransport: ConnectorHTTPTransport, @unchecked Sendable {
    private let base: any ConnectorHTTPTransport
    private let lock = NSLock()
    /// One per request; nil where nothing answered.
    private var statusCodes: [Int?] = []

    init(_ base: any ConnectorHTTPTransport) { self.base = base }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        do {
            let (data, response) = try await base.data(for: request)
            note((response as? HTTPURLResponse)?.statusCode)
            return (data, response)
        } catch {
            note(nil)
            throw error
        }
    }

    private func note(_ code: Int?) {
        lock.lock(); defer { lock.unlock() }
        statusCodes.append(code)
    }

    /// A refusal counts as one of the key only when nothing accepted it: a
    /// service may take the key and still close one page of it.
    var failure: CapabilityConnectionCheck.Result {
        lock.lock(); defer { lock.unlock() }
        guard let answered = statusCodes.last, let last = answered else { return .noAnswer }
        let wasAccepted = statusCodes.contains { $0.map((200...299).contains) ?? false }
        return !wasAccepted && (last == 401 || last == 403) ? .keyRefused : .serviceError
    }
}
