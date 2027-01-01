import Foundation
import ASTRACore
import ASTRAModels

/// Why no task gets a connection that a person turned on. A run leaves such a
/// connection out without a word (`PluginRuntimeProjection`,
/// `TaskCapabilityResolver.allConnectors`), so the pages say it.
enum CapabilityConnectionObstacle: Equatable, Sendable {
    /// The installed version of its capability asks for another sign-in.
    case signsInAnotherWay
    /// A key would go over a connection that is not protected.
    case unsafeAddress

    /// `componentID` is the part of `package` that the account is for.
    /// It reads the saved row only: no Keychain and no network.
    static func of(_ account: Connector, componentID: String, package: PluginPackage?) -> CapabilityConnectionObstacle? {
        if let package, package.connectors.contains(where: {
            CapabilityResourceOrigin.componentID(for: $0) == componentID
                && PluginRuntimeProjection.signsInWithWithdrawnMethod(account, spec: $0, package: package)
        }) { return .signsInAnotherWay }
        return ConnectorSecurityPolicy.isRuntimeSafe(account) ? nil : .unsafeAddress
    }

    var sentence: String {
        switch self {
        case .signsInAnotherWay: "It signs in another way than this version asks. Connect it again."
        case .unsafeAddress: "Its address must start with https."
        }
    }
}
