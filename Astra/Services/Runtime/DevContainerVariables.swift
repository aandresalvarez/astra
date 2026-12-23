import Foundation

/// The variable substitutions a dev container file may use.
///
/// `${localEnv:…}` is the one that reaches outside the project: it copies a
/// value from this Mac into the container. A project file must not be able to
/// take the person's tokens that way, so only names that describe the person's
/// session are copied. Any other name uses the default the file gives, and is
/// reported when it gives none.
struct DevContainerVariables {
    struct Expansion: Equatable {
        var value: String
        /// Substitutions ASTRA did not make and that had no default.
        var unresolved: [Unresolved] = []
    }

    enum Unresolved: Equatable {
        case hostVariable(String)
        case containerVariable(String)

        var reason: String {
            switch self {
            case .hostVariable(let name):
                return "It copies \(name) from this Mac. ASTRA does not pass the Mac's own variables into a project's container."
            case .containerVariable(let name):
                return "It uses \(name) from inside the container, which is not known before the container is made."
            }
        }
    }

    static let copiedHostNames: Set<String> = ["HOME", "USER", "LOGNAME", "LANG", "LC_ALL", "TZ", "TERM"]
    /// Set only on Windows. Definitions write `${localEnv:HOME}${localEnv:USERPROFILE}`
    /// so that one half is empty on each system.
    static let windowsHostNames: Set<String> = ["USERPROFILE", "USERNAME", "HOMEDRIVE", "HOMEPATH", "APPDATA", "LOCALAPPDATA"]

    var localWorkspaceFolder: String
    var containerWorkspaceFolder: String?
    var devcontainerID: String
    var hostEnvironment: [String: String]
    /// Variables the definition itself sets in the container.
    var containerEnvironment: [String: String] = [:]
    /// What a Compose service sets in the container, when the definition
    /// works in one. The definition's own variables come first.
    var serviceEnvironment: [String: String] = [:]
    /// Whether a variable only the image can answer stays as written, for the
    /// container service to fill in (`expandingContainerValues`). Off for what
    /// has to be known before there is an image, such as a path.
    var keepsImageVariables = false

    func expand(_ text: String) -> Expansion {
        var result = Expansion(value: "")
        var rest = Substring(text)
        while let open = rest.range(of: "${") {
            guard let close = rest[open.upperBound...].firstIndex(of: "}") else { break }
            result.value += rest[..<open.lowerBound]
            let token = String(rest[open.upperBound..<close])
            switch resolve(token) {
            case .value(let value): result.value += value
            case .unresolved(let reason): result.unresolved.append(reason)
            // `${NAME}` in a command belongs to the shell that will run it.
            case .notASubstitution: result.value += "${\(token)}"
            }
            rest = rest[rest.index(after: close)...]
        }
        result.value += rest
        return result
    }

    private enum Resolution {
        case value(String)
        case unresolved(Unresolved)
        case notASubstitution
    }

    private func resolve(_ token: String) -> Resolution {
        let parts = token.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false).map(String.init)
        let name = parts.count > 1 ? parts[1] : ""
        let fallback = parts.count > 2 ? parts[2] : nil
        switch parts[0] {
        case "localWorkspaceFolder": return .value(localWorkspaceFolder)
        case "localWorkspaceFolderBasename": return .value((localWorkspaceFolder as NSString).lastPathComponent)
        case "containerWorkspaceFolder":
            return containerWorkspaceFolder.map(Resolution.value) ?? .notASubstitution
        case "containerWorkspaceFolderBasename":
            return containerWorkspaceFolder.map { .value(($0 as NSString).lastPathComponent) } ?? .notASubstitution
        case "devcontainerId": return .value(devcontainerID)
        case "localEnv", "env":
            guard !name.isEmpty else { return .notASubstitution }
            if Self.copiedHostNames.contains(name), let value = hostEnvironment[name], !value.isEmpty { return .value(value) }
            if let fallback { return .value(fallback) }
            if Self.copiedHostNames.contains(name) || Self.windowsHostNames.contains(name) { return .value("") }
            return .unresolved(.hostVariable(name))
        case "containerEnv":
            guard !name.isEmpty else { return .notASubstitution }
            if let value = containerEnvironment[name] ?? serviceEnvironment[name] { return .value(value) }
            if keepsImageVariables { return .notASubstitution }
            if let fallback { return .value(fallback) }
            return .unresolved(.containerVariable(name))
        default: return .notASubstitution
        }
    }

    /// Fills in what was left for the image to answer. A name the image does
    /// not set gives the default, or nothing.
    static func expandingContainerValues(in text: String, image: [String: String]) -> String {
        var result = ""
        var rest = Substring(text)
        while let open = rest.range(of: "${containerEnv:"), let close = rest[open.upperBound...].firstIndex(of: "}") {
            let parts = rest[open.upperBound..<close].split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            result += rest[..<open.lowerBound]
            result += image[String(parts[0])] ?? (parts.count > 1 ? String(parts[1]) : "")
            rest = rest[rest.index(after: close)...]
        }
        return result + rest
    }
}
