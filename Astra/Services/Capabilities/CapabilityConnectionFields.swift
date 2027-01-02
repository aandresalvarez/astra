import Foundation
import ASTRACore
import ASTRAModels

/// One field of a connection, as a page asks for it and names it.
struct CapabilityConnectionField: Identifiable, Equatable, Sendable {
    /// `identifier` is an e-mail or a login name: it is kept with the keys,
    /// and it may be shown. A `secret` never is.
    enum Kind: Sendable { case address, identifier, secret, setting }

    let key: String
    let label: String
    let hint: String
    let kind: Kind
    var isRequired = true
    var isList = false

    var id: String { key }
}

/// What a capability can connect to: one of its connector components.
struct CapabilityConnectionKind: Identifiable, Equatable, Sendable {
    /// The component ID, which `addConnection` takes.
    let id: String
    let name: String
    let fields: [CapabilityConnectionField]
    var takesProjects = false
    var defaultAddress = ""
}

/// Why a change of a connection was refused. Nothing was changed.
enum CapabilityConnectionError: Error, Equatable, LocalizedError {
    case emptyName
    case nameTaken(workspace: String)
    case badAddress(String)
    case missingField(label: String)
    case valueRefused(String)
    case gone
    case notOfThisCapability
    case updateFirst
    case cannotTurnOff
    /// An earlier change is saved but not finished, or not confirmed.
    case finishFirst

    var errorDescription: String? {
        switch self {
        case .emptyName: "Give the connection a name."
        case .nameTaken(let workspace):
            workspace.isEmpty ? "Another connection has this name." : "Another connection in \(workspace) has this name."
        case .badAddress(let why): why
        case .missingField(let label): "Fill in \(label)."
        case .valueRefused(let why): why
        case .gone: "This connection was removed."
        case .notOfThisCapability: "This connection belongs to another capability."
        case .updateFirst: "Update this capability first."
        case .finishFirst: "An earlier change is not finished yet. Finish it first."
        case .cannotTurnOff: "This belongs to the workspace. It has no off switch: remove it instead."
        }
    }
}

/// Reads a capability's definition into the fields a page shows. Storage
/// follows `PluginConnectorFieldTrust`: what it keeps in the Keychain is a
/// secret or an identifier here, whatever the definition called it.
enum CapabilityConnectionFields {
    /// The key of the address field of a connector that declares none.
    static let addressKey = "account.baseURL"

    static func kinds(of package: PluginPackage) -> [CapabilityConnectionKind] {
        package.connectors.map { kind(of: $0, in: package) }
    }

    static func kind(of connector: PluginConnector, in package: PluginPackage) -> CapabilityConnectionKind {
        CapabilityConnectionKind(
            id: CapabilityResourceOrigin.componentID(for: connector),
            name: connector.name,
            fields: fields(of: connector, in: package),
            takesProjects: takesProjects(connector, in: package),
            // "https://yourcompany.…" says what to type; it is no address.
            defaultAddress: ConnectorPreflightService.isPlaceholderBaseURL(connector.baseURL) ? "" : connector.baseURL
        )
    }

    static func connector(for componentID: String, in package: PluginPackage) -> PluginConnector? {
        package.connectors.first { CapabilityResourceOrigin.componentID(for: $0) == componentID }
    }

    /// Only where the projects are a plain setting: one that is kept with the
    /// keys is not read to be shown, and no workspace lays its own over it.
    static func takesProjects(_ connector: PluginConnector, in package: PluginPackage) -> Bool {
        guard let key = ConnectionSwitch.projectsKey(forService: connector.serviceType) else { return false }
        return PluginConnectorFieldTrust.asStored(connector, in: package).configHints.contains { $0.key == key }
    }

    private static func fields(of connector: PluginConnector, in package: PluginPackage) -> [CapabilityConnectionField] {
        var fields: [CapabilityConnectionField] = []
        if let declared = connector.accountBaseURLField {
            fields.append(.init(key: declared.key, label: "Address", hint: declared.hint, kind: .address))
        } else if !connector.baseURL.isEmpty {
            fields.append(.init(key: addressKey, label: "Address", hint: connector.baseURL, kind: .address))
        }
        let declaredCredentials = Set(connector.credentialHints.map(\.key))
        let stored = PluginConnectorFieldTrust.asStored(connector, in: package)
        fields += stored.credentialHints.map { hint in
            CapabilityConnectionField(
                key: hint.key, label: label(for: hint.key, serviceType: connector.serviceType), hint: hint.hint,
                kind: SecretEntryPresentation.isIdentifierKey(hint.key) ? .identifier : .secret,
                // A setting kept as a key is still a setting: it may be empty.
                isRequired: declaredCredentials.contains(hint.key)
            )
        }
        fields += stored.configHints.filter { !$0.isAccountStructure }.map { hint in
            CapabilityConnectionField(
                key: hint.key, label: label(for: hint.key, serviceType: connector.serviceType), hint: hint.hint,
                kind: .setting, isRequired: false, isList: hint.isList
            )
        }
        return fields
    }

    /// The settings of `account` that may be shown and edited as plain text:
    /// those a definition ASTRA ships declares. An old account can still hold
    /// a token under a harmless name; that one belongs with the keys.
    static func plainSettingKeys(of account: Connector, definitions: [PluginPackage]) -> [String] {
        let keys = account.configKeys.filter { !RunSecretRedaction.isSecretKey($0) }
        guard let origin = account.originPackageID else { return keys }
        let withheld = PluginConnectorFieldTrust.settingKeysStoredAsCredentials(
            originPackageID: origin, originComponentID: account.originComponentID, accountKeys: keys, definitions: definitions)
        return keys.filter { !withheld.contains($0) }
    }

    /// "JIRA_API_TOKEN" of the service "jira" reads "API token".
    static func label(for key: String, serviceType: String) -> String {
        var words = key.split(separator: "_").map { $0.lowercased() }
        if words.count > 1, words[0] == serviceType.lowercased() { words.removeFirst() }
        guard !words.isEmpty else { return key }
        let acronyms: Set<String> = ["api", "id", "url", "gcp", "sso", "ssh", "aws"]
        return words.enumerated().map { index, word in
            if acronyms.contains(word) { return word.uppercased() }
            return index == 0 ? word.prefix(1).uppercased() + word.dropFirst() : word
        }.joined(separator: " ")
    }
}
