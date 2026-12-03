import Foundation
import Testing
import ASTRALogging
import ASTRAModels
@testable import ASTRA
@testable import ASTRAPersistence

/// A credential cleanup's log line says what happened. It used to read
/// `connector.deleted` or `skill.deleted` whether or not the Keychain delete
/// worked, and didn't say when the namespace removed was one a live
/// connector had replaced, so a cleanup retried at every launch while the
/// Keychain couldn't be opened read as one deleting live connectors.
@MainActor
@Suite("Credential cleanup log lines")
struct CredentialCleanupAuditTests {
    /// Outside a private vault the test binary is kept from the Keychain, so
    /// every delete is refused, as it is in the app while the dedicated
    /// keychain can't be opened.
    @Test("A connector cleanup the Keychain refused logs a failure, not a deletion")
    func refusedConnectorCleanupLogsFailure() throws {
        let connector = Connector(name: "Jira", serviceType: "jira", baseURL: "https://jira.example.invalid")
        let capture = CredentialCleanupLogCapture()

        #expect(!connector.keychainCleanup.run())

        let line = try #require(capture.lines(naming: connector.id).only)
        #expect(line.message.contains("result=failed"), "\(line.message)")
        #expect(line.message.contains("cleanup=deleted_connector"), "\(line.message)")
        #expect(line.logLevel == .warning)
    }

    /// A missing item is already gone, so a retry of a cleanup that ran
    /// before settles it.
    @Test("A connector cleanup with nothing left to delete logs a removal")
    func clearedConnectorCleanupLogsRemoval() throws {
        try AstraSecureKeychainTestSupport.withPrivateVault {
            let connector = Connector(name: "REDCap", serviceType: "redcap", baseURL: "https://redcap.example.invalid")
            let capture = CredentialCleanupLogCapture()

            #expect(connector.keychainCleanup.run(cause: .retiredGeneration))

            let line = try #require(capture.lines(naming: connector.id).only)
            #expect(line.message.contains("result=removed"), "\(line.message)")
            #expect(line.message.contains("cleanup=retired_generation"), "\(line.message)")
            #expect(line.logLevel == .info)
        }
    }

    /// Another suite may swap the skill secret seam while this runs, so the
    /// line is held to the result the cleanup returned, whichever it was.
    @Test("A skill cleanup's line reports the result it returned")
    func skillCleanupLogsItsResult() throws {
        func check(_ skillID: UUID) throws {
            let capture = CredentialCleanupLogCapture()
            let cleared = SkillKeychainCleanup(skillID: skillID).run()
            let line = try #require(capture.lines(naming: skillID).only)
            #expect(line.message.contains(cleared ? "result=removed" : "result=failed"), "\(line.message)")
            #expect(line.logLevel == (cleared ? .info : .warning))
        }
        try check(UUID())
        try AstraSecureKeychainTestSupport.withPrivateVault { try check(UUID()) }
    }
}

/// Collects the Keychain log lines this process emits while it lives. Every
/// suite logs and the post is synchronous on the logging thread, so lines
/// are picked out by the entity ID they name.
final class CredentialCleanupLogCapture: @unchecked Sendable {
    private let lock = NSLock()
    private var collected: [LogEntry] = []
    private var observer: (any NSObjectProtocol)?

    init() {
        observer = NotificationCenter.default.addObserver(
            forName: .appLoggerDidAppendEntry, object: nil, queue: nil
        ) { [weak self] notification in
            guard let self, let entry = notification.userInfo?["entry"] as? LogEntry,
                  entry.category == "Keychain" else { return }
            self.lock.lock()
            defer { self.lock.unlock() }
            self.collected.append(entry)
        }
    }

    /// The `connector.deleted` and `skill.deleted` lines naming `id`.
    func lines(naming id: UUID) -> [LogEntry] {
        lock.lock()
        defer { lock.unlock() }
        return collected.filter {
            $0.message.contains(id.uuidString)
                && ($0.message.hasPrefix("connector.deleted") || $0.message.hasPrefix("skill.deleted"))
        }
    }

    deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }
}

extension Array {
    /// The single element, or nil when there are none or several.
    fileprivate var only: Element? { count == 1 ? first : nil }
}
