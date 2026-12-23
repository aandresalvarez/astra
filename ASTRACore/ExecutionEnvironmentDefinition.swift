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

/// A service the project's Compose file starts beside the workspace service,
/// such as a database. ASTRA runs it as a container of its own on the task's
/// network, where the other services reach it by `name`. It gets no folder of
/// this Mac and no credential.
public struct ExecutionEnvironmentCompanionService: Codable, Equatable, Hashable, Sendable {
    /// When Docker should call the service healthy, as the Compose file says.
    /// Durations are in seconds.
    public struct HealthCheck: Codable, Equatable, Hashable, Sendable {
        /// A shell line, run inside the service's own container. Empty when
        /// the project turns the image's own check off.
        public var command: String
        public var interval: Int?
        public var timeout: Int?
        public var retries: Int?
        public var startPeriod: Int?

        public init(command: String, interval: Int? = nil, timeout: Int? = nil, retries: Int? = nil, startPeriod: Int? = nil) {
            self.command = command
            self.interval = interval
            self.timeout = timeout
            self.retries = retries
            self.startPeriod = startPeriod
        }
    }

    public var name: String
    public var image: String
    /// `nil` keeps the image's own; an empty list clears it.
    public var entrypoint: [String]?
    public var command: [String]?
    public var variables: [String: String]?
    /// Names the file passes through and nothing gives a value to. The
    /// container is made without them, also when its image sets one.
    public var unsetVariables: [String]?
    public var user: String?
    public var workingDirectory: String?
    /// Folders the service keeps in volumes of its own container. They last
    /// as long as that container does.
    public var volumePaths: [String]?
    public var healthCheck: HealthCheck?
    /// Another service waits for this one to be healthy before it starts.
    public var waitsUntilHealthy: Bool?
    public var usesInit: Bool?

    public init(
        name: String,
        image: String,
        entrypoint: [String]? = nil,
        command: [String]? = nil,
        variables: [String: String] = [:],
        unsetVariables: [String] = [],
        user: String? = nil,
        workingDirectory: String? = nil,
        volumePaths: [String] = [],
        healthCheck: HealthCheck? = nil,
        waitsUntilHealthy: Bool = false,
        usesInit: Bool = false
    ) {
        self.name = name
        self.image = image
        self.entrypoint = entrypoint
        self.command = command
        self.variables = variables.isEmpty ? nil : variables
        self.unsetVariables = unsetVariables.isEmpty ? nil : Array(Set(unsetVariables)).sorted()
        self.user = user
        self.workingDirectory = workingDirectory
        self.volumePaths = volumePaths.isEmpty ? nil : volumePaths
        self.healthCheck = healthCheck
        self.waitsUntilHealthy = waitsUntilHealthy ? true : nil
        self.usesInit = usesInit ? true : nil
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
        kind == .dockerfile || kind == .devcontainer || kind == .dockerCompose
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
            var unsetVariables: [String]?
            var setup: [ExecutionEnvironmentSetupCommand]?
            var leftOut: [ExecutionEnvironmentLeftOutItem]?
            var companions: [ExecutionEnvironmentCompanionService]?
            var files: [String]?
            var features: ExecutionEnvironmentFeatureBuild?
        }
        guard featureBuild != nil || buildTarget != nil || buildContextPath != nil || buildArguments != nil || namedVolumes != nil
                || containerVariables != nil || unsetContainerVariables != nil || setupCommands != nil || leftOutItems != nil
                || companionServices != nil || definitionFiles != nil else { return nil }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let fields = Fields(
            target: buildTarget, context: buildContextPath, arguments: buildArguments, volumes: namedVolumes,
            variables: containerVariables, unsetVariables: unsetContainerVariables, setup: setupCommands, leftOut: leftOutItems,
            companions: companionServices, files: definitionFiles, features: featureBuild
        )
        guard let data = try? encoder.encode(fields) else { return nil }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
