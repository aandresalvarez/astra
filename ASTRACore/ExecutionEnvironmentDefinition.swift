import CryptoKit
import Foundation

// What a project's own container definition says, beyond the image to run.
// Plain values saved inside `WorkspaceExecutionEnvironment`; the app target's
// `ContainerDefinitionResolver` fills them from the project's files.

/// A volume the project declares. ASTRA owns the volume itself; `name` is the
/// project's name for it, not the Docker volume's.
public struct ExecutionEnvironmentNamedVolume: Codable, Equatable, Hashable, Sendable {
    public var name: String
    public var containerPath: String

    public init(name: String, containerPath: String) {
        self.name = name
        self.containerPath = containerPath
    }
}

/// A command the project declares for preparing its container.
public struct ExecutionEnvironmentSetupCommand: Codable, Equatable, Hashable, Sendable {
    public enum Phase: String, Codable, Sendable {
        /// Once, when the environment is first created.
        case create
        /// Each time the container starts.
        case start
    }

    public var phase: Phase
    /// Commands that share a `group` may run at the same time; groups run in
    /// the order they are listed.
    public var group: String
    /// What to run, without a shell. A definition's shell line is stored as
    /// `/bin/sh -c <line>`.
    public var arguments: [String]

    public init(phase: Phase, group: String, arguments: [String]) {
        self.phase = phase
        self.group = group
        self.arguments = arguments
    }
}

/// Something the definition asks for that ASTRA does not apply, and why, in
/// words a person can read.
public struct ExecutionEnvironmentLeftOutItem: Codable, Equatable, Hashable, Sendable {
    public var item: String
    public var reason: String

    public init(item: String, reason: String) {
        self.item = item
        self.reason = reason
    }
}

/// The dev container features a definition lists, when the dev container build
/// tool installs them into the image. Absent when the definition lists none,
/// or when the tool was not on this Mac and the features were left out.
public struct ExecutionEnvironmentFeatureBuild: Codable, Equatable, Hashable, Sendable {
    /// The image the features go on. `nil` when the definition builds a
    /// Dockerfile, which `dockerfilePath` names.
    public var baseImage: String?
    /// The definition's `features` as JSON, keys sorted and substitutions made.
    public var features: String
    /// `overrideFeatureInstallOrder`, as written.
    public var installOrder: [String]?
    /// The project's lock file for its features, which pins their versions.
    public var lockfilePath: String?
    /// The definition's `remoteUser` and `containerUser`, substitutions made.
    /// A feature's install script is told them, and sets up its tools for
    /// that user.
    public var remoteUser: String?
    public var containerUser: String?

    public init(
        baseImage: String? = nil, features: String, installOrder: [String]? = nil, lockfilePath: String? = nil,
        remoteUser: String? = nil, containerUser: String? = nil
    ) {
        self.baseImage = baseImage
        self.features = features
        self.installOrder = installOrder
        self.lockfilePath = lockfilePath
        self.remoteUser = remoteUser
        self.containerUser = containerUser
    }

    /// Everything the image is built from besides the project's files, as one
    /// text that is the same for the same build.
    public var identity: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return (try? encoder.encode(self)).map { String(decoding: $0, as: UTF8.self) } ?? features
    }
}

extension WorkspaceExecutionEnvironment {
    /// The environment comes from files in the project, so `sourcePath` names
    /// the folder those files describe.
    public var isProjectDefinition: Bool {
        kind == .dockerfile || kind == .devcontainer
    }

    /// Covers the definition fields in `signatureFingerprint`. `nil` when none
    /// is set, so an environment saved before they existed keeps its signature.
    /// A digest, because the signature is logged and variables can be long.
    var definitionFieldsDigest: String? {
        struct Fields: Encodable {
            var target: String?
            var context: String?
            var arguments: [String: String]?
            var volumes: [ExecutionEnvironmentNamedVolume]?
            var variables: [String: String]?
            var setup: [ExecutionEnvironmentSetupCommand]?
            var leftOut: [ExecutionEnvironmentLeftOutItem]?
            var features: ExecutionEnvironmentFeatureBuild?
        }
        guard featureBuild != nil || buildTarget != nil || buildContextPath != nil || buildArguments != nil || namedVolumes != nil
                || containerVariables != nil || setupCommands != nil || leftOutItems != nil else { return nil }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let fields = Fields(
            target: buildTarget, context: buildContextPath, arguments: buildArguments, volumes: namedVolumes,
            variables: containerVariables, setup: setupCommands, leftOut: leftOutItems, features: featureBuild
        )
        guard let data = try? encoder.encode(fields) else { return nil }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
