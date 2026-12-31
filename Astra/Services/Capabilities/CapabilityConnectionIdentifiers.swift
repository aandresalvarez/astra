import Foundation
import ASTRACore
import ASTRAModels
import ASTRAPersistence

/// Reads what may be shown of a connection's saved fields: an e-mail or a
/// login name. They are kept with the keys, so this is a Keychain read:
/// never call it on the main actor. A field that names a secret is not read.
enum CapabilityConnectionIdentifiers {
    static func read(_ account: PluginCredentialReadiness.Account, store: SecretStore = KeychainSecretStore()) -> [String: String] {
        let entityIDs = KeychainSecretStore.connectorEntityIDs(
            id: account.id, serviceType: account.serviceType, baseURL: account.baseURL, originPackageID: account.originPackageID,
            originComponentID: account.originComponentID, credentialNamespaceID: account.credentialNamespaceID)
        var values: [String: String] = [:]
        for key in account.credentialKeys where SecretEntryPresentation.isIdentifierKey(key) && !OutlookCredentialIdentity.isInternalKey(key) {
            for entityID in entityIDs {
                let outcome = store.read(key: key, entityID: entityID)
                if case .value(let value) = outcome, !value.isEmpty { values[key] = value }
                // Refused or found: an older place would answer for another key.
                if outcome != .missing { break }
            }
        }
        return values
    }
}
