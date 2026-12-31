import Foundation
import ASTRACore
import ASTRAModels
import ASTRAPersistence

/// What may be shown of a connection's saved fields: an e-mail or a login name.
/// They are kept with the keys, so `read` is a Keychain read: never call it on
/// the main actor. A field that names a secret is not read.
struct CapabilityConnectionIdentifiers: Equatable, Sendable {
    private(set) var values: [String: String] = [:]
    /// Something is saved, and the Keychain does not give it to ASTRA.
    private(set) var unreadable: Set<String> = []

    mutating func saved(_ value: String, forKey key: String) {
        values[key] = value
        unreadable.remove(key)
    }

    static func read(_ account: PluginCredentialReadiness.Account, store: SecretStore = KeychainSecretStore()) -> Self {
        let entityIDs = KeychainSecretStore.connectorEntityIDs(
            id: account.id, serviceType: account.serviceType, baseURL: account.baseURL, originPackageID: account.originPackageID,
            originComponentID: account.originComponentID, credentialNamespaceID: account.credentialNamespaceID)
        var found = Self()
        for key in account.credentialKeys where SecretEntryPresentation.isIdentifierKey(key) && !OutlookCredentialIdentity.isInternalKey(key) {
            for entityID in entityIDs {
                let outcome = store.read(key: key, entityID: entityID)
                if case .value(let value) = outcome, !value.isEmpty { found.values[key] = value }
                if outcome == .unavailable { found.unreadable.insert(key) }
                // Refused or found: an older place would answer for another key.
                if outcome != .missing { break }
            }
        }
        return found
    }
}
