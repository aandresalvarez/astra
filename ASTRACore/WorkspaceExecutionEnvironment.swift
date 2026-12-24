import Foundation

// Moved from `Astra/Services/Runtime/ExecutionEnvironment.swift` as part of
// Track A2 (breaking the Models↔Runtime cycle documented in
// docs/architecture/swiftpm-target-extraction-models-persistence.md, Finding 2):
// `Astra/Models/AgentTask.swift` and `Astra/Models/TaskRun.swift` construct and
// decode these types directly. Everything here is a pure value type
// (Codable/Equatable/Sendable, Foundation-only) with one narrow exception —
// `ExecutionEnvironmentCredentialProjection`'s GCP-ADC host-path check, which
// needs `ExecutionSandbox`'s broad-root denylist and cannot duplicate or pull
// in that ~1,070-line security policy file. That one check goes through the
// `ExecutionPathSafety` seam declared in `RuntimeSeams.swift`; the app
// target's `ExecutionSandbox` conforms and registers via
// `RuntimeSeamRegistration.swift`. No other logic changed: `Codable`
// conformance is still fully synthesized (no custom `CodingKeys`/
// `init(from:)`/`encode(to:)` before or after this move), so persisted JSON
// (`AgentTask.executionEnvironmentSnapshotJSON`,
// `TaskRun.executionEnvironmentSnapshotJSON`,
// `Workspace.activeExecutionEnvironmentJSON`) is byte-identical.

public enum ExecutionEnvironmentKind: String, Codable, CaseIterable, Sendable {
    case host
    case dockerImage = "docker_image"
    case dockerfile
    case dockerCompose = "docker_compose"
    case devcontainer
    case dockerContainer = "docker_container"

    public var isContainerized: Bool { self != .host }
}

public enum ExecutionEnvironmentProviderPlacement: String, Codable, Sendable {
    case host
    case container
}

public enum ExecutionEnvironmentMountAccess: String, Codable, Sendable {
    case readWrite = "rw"
    case readOnly = "ro"
}

public enum ExecutionEnvironmentMountRole: String, Codable, Sendable {
    case workspace
    case taskFolder = "task_folder"
    case additionalPath = "additional_path"
    case input
    case credential
}

public struct ExecutionEnvironmentMount: Codable, Equatable, Hashable, Sendable {
    public var hostPath: String
    public var containerPath: String
    public var access: ExecutionEnvironmentMountAccess
    public var role: ExecutionEnvironmentMountRole

    public init(
        hostPath: String,
        containerPath: String,
        access: ExecutionEnvironmentMountAccess,
        role: ExecutionEnvironmentMountRole
    ) {
        self.hostPath = WorkspacePathPresentation.standardizedPath(hostPath)
        self.containerPath = Self.normalizedContainerPath(containerPath)
        self.access = access
        self.role = role
    }

    private static func normalizedContainerPath(_ path: String) -> String {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let prefixed = trimmed.hasPrefix("/") ? trimmed : "/\(trimmed)"
        return URL(fileURLWithPath: prefixed).standardizedFileURL.path
    }
}

public enum ExecutionEnvironmentCredentialProjectionKind: String, Codable, Sendable {
    case gcpADC = "gcp_adc"
    case serviceAccountFile = "service_account_file"
    case genericDirectory = "generic_directory"
    case genericFile = "generic_file"
}

public struct ExecutionEnvironmentCredentialProjection: Codable, Equatable, Hashable, Sendable {
    public static let gcpADCID = "gcp_adc"
    public static let gcpADCContainerPath = "/root/.config/gcloud"
    public static let gcpADCFileName = "application_default_credentials.json"
    /// Has `gcloud` and `bq` sign in with the file the libraries read. Without
    /// it they open gcloud's own account store for writing, which the
    /// read-only mount refuses, and every command that signs in fails.
    public static let gcpADCCommandLineKey = "CLOUDSDK_AUTH_CREDENTIAL_FILE_OVERRIDE"

    public var id: String
    public var kind: ExecutionEnvironmentCredentialProjectionKind
    public var displayName: String
    public var hostPath: String
    public var containerPath: String
    public var access: ExecutionEnvironmentMountAccess
    public var environment: [String: String]

    public init(
        id: String,
        kind: ExecutionEnvironmentCredentialProjectionKind,
        displayName: String,
        hostPath: String,
        containerPath: String,
        access: ExecutionEnvironmentMountAccess = .readOnly,
        environment: [String: String] = [:]
    ) {
        self.id = Self.cleanString(id) ?? kind.rawValue
        self.kind = kind
        self.displayName = Self.cleanString(displayName) ?? kind.rawValue
        self.hostPath = WorkspacePathPresentation.standardizedPath(hostPath)
        self.containerPath = Self.normalizedContainerPath(containerPath)
        self.access = access
        self.environment = Self.normalizedEnvironment(environment)
    }

    public static func defaultGCPADCHostPath(
        homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path
    ) -> String {
        (WorkspacePathPresentation.standardizedPath(homeDirectory) as NSString)
            .appendingPathComponent(".config/gcloud")
    }

    public static func gcpADC(
        hostPath: String = defaultGCPADCHostPath(),
        containerPath: String = gcpADCContainerPath
    ) -> ExecutionEnvironmentCredentialProjection {
        let file = (containerPath as NSString).appendingPathComponent(gcpADCFileName)
        return ExecutionEnvironmentCredentialProjection(
            id: gcpADCID,
            kind: .gcpADC,
            displayName: "GCP Application Default Credentials",
            hostPath: hostPath,
            containerPath: containerPath,
            access: .readOnly,
            environment: [
                "CLOUDSDK_CONFIG": containerPath,
                "GOOGLE_APPLICATION_CREDENTIALS": file,
                gcpADCCommandLineKey: file
            ]
        )
    }

    public func sanitizedForRuntime() -> ExecutionEnvironmentCredentialProjection? {
        switch kind {
        case .gcpADC:
            guard id == Self.gcpADCID,
                  Self.isApprovedGCPADCHostPath(hostPath),
                  !hostPath.isEmpty else {
                return nil
            }
            return Self.gcpADC(hostPath: hostPath)
        case .serviceAccountFile, .genericDirectory, .genericFile:
            return nil
        }
    }

    public var mount: ExecutionEnvironmentMount {
        ExecutionEnvironmentMount(
            hostPath: hostPath,
            containerPath: containerPath,
            access: access,
            role: .credential
        )
    }

    private static func cleanString(_ value: String?) -> String? {
        let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func normalizedContainerPath(_ path: String) -> String {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let prefixed = trimmed.hasPrefix("/") ? trimmed : "/\(trimmed)"
        return URL(fileURLWithPath: prefixed).standardizedFileURL.path
    }

    private static func normalizedEnvironment(_ environment: [String: String]) -> [String: String] {
        environment.reduce(into: [String: String]()) { result, pair in
            let (key, value) = pair
            let cleanedKey = cleanEnvironmentKey(key)
            guard !cleanedKey.isEmpty else { return }
            let cleanedValue = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleanedValue.isEmpty else { return }
            result[cleanedKey] = cleanedValue
        }
    }

    private static func cleanEnvironmentKey(_ value: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.range(of: #"^[A-Za-z_][A-Za-z0-9_]*$"#, options: .regularExpression) != nil else {
            return ""
        }
        return trimmed
    }

    /// Goes through the `ExecutionPathSafety` seam rather than calling
    /// `ExecutionSandbox` directly — see this file's header comment.
    private static func isApprovedGCPADCHostPath(_ path: String) -> Bool {
        let standardized = WorkspacePathPresentation.standardizedPath(path)
        guard !standardized.isEmpty else { return false }
        let nsPath = standardized as NSString
        guard nsPath.lastPathComponent == "gcloud",
              (nsPath.deletingLastPathComponent as NSString).lastPathComponent == ".config" else {
            return false
        }
        let checker = ExecutionPathSafety.required
        // `canonicalize` returns nil only for input it judges unsafe to even
        // resolve (empty, an interior newline, or a relative path that can't
        // anchor a sandbox rule) — never because the directory doesn't exist
        // yet. Fail closed rather than silently skipping the root checks.
        guard let canonical = checker.canonicalize(standardized) else {
            return false
        }
        guard !checker.isForbiddenReadableRoot(canonical),
              !checker.isForbiddenWritableRoot(canonical),
              !checker.isOverlyBroadRoot(canonical) else {
            return false
        }
        return true
    }
}

public struct WorkspaceExecutionEnvironment: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 1

    public var version: Int
    public var id: String
    public var kind: ExecutionEnvironmentKind
    public var displayName: String
    public var sourcePath: String?
    public var image: String?
    public var imageDigest: String?
    public var dockerfilePath: String?
    public var composeFilePath: String?
    public var composeService: String?
    public var containerName: String?
    public var runtimeExecutablePath: String?
    public var providerPlacement: ExecutionEnvironmentProviderPlacement?
    public var containerWorkingDirectory: String
    public var mounts: [ExecutionEnvironmentMount]
    public var environmentKeyAllowlist: [String]
    public var networkMode: String
    public var user: String?
    public var privileged: Bool
    public var allowCredentialEnvironment: Bool
    public var credentialProjections: [ExecutionEnvironmentCredentialProjection]?
    public var configFingerprint: String?
    // Filled when the environment comes from the project's own container files
    // (`ContainerDefinitionResolver`). All optional: an environment saved
    // before they existed decodes with none of them and behaves as it did.
    public var buildTarget: String?
    public var buildContextPath: String?
    public var buildArguments: [String: String]?
    public var namedVolumes: [ExecutionEnvironmentNamedVolume]?
    public var containerVariables: [String: String]?
    /// Names a Compose file passes through and nothing gives a value to. The
    /// container is made without them, also when its image sets one.
    public var unsetContainerVariables: [String]?
    public var setupCommands: [ExecutionEnvironmentSetupCommand]?
    public var leftOutItems: [ExecutionEnvironmentLeftOutItem]?
    // What a person chose in the Environment box. Optional for the same reason.
    /// The build stage is the person's choice and not the definition's.
    public var buildTargetIsChosen: Bool?
    /// Only in a workspace that is set to Host: the container it used before,
    /// encoded, so that choosing Container brings back the same one.
    public var previousContainerJSON: String?
    /// The services a Compose file starts beside this one, in the order they
    /// start.
    public var companionServices: [ExecutionEnvironmentCompanionService]?
    /// The files `configFingerprint` was made from, in that order, when the
    /// definition cannot be read again without Docker's Compose plugin.
    public var definitionFiles: [String]?
    public var featureBuild: ExecutionEnvironmentFeatureBuild?
    // The credentials the person said no to, by projection ID, and the task it
    // was said in. A chained, corrective or forked task starts from a copy of
    // its source's environment, so nothing may read the first without the
    // second. Private for that reason: `declines(_:for:)` is the one place
    // that decides whether a task said no.
    private var declinedCredentialIDs: [String]?
    private var credentialsDeclinedInTask: UUID?
    /// The Mac folders those credentials were to come from. The connection
    /// that named one is gone after a no, and a mount can still show it.
    public private(set) var declinedCredentialFolders: [String]?

    /// Whether the person said no to this credential for `taskID`. True for
    /// every task when the no was not about one task.
    public func declines(_ credentialID: String, for taskID: UUID) -> Bool {
        guard declinedCredentialIDs?.contains(credentialID) == true else { return false }
        return credentialsDeclinedInTask == nil || credentialsDeclinedInTask == taskID
    }

    /// Disconnects the credential and keeps the person's no: for one task,
    /// or, with nil, wherever this environment goes. A no for everything is not narrowed by a later one.
    public mutating func decline(_ credentialID: String, onlyIn taskID: UUID?) {
        let folders = effectiveCredentialProjections.filter { $0.id == credentialID }.map(\.hostPath)
        if !folders.isEmpty { declinedCredentialFolders = Set((declinedCredentialFolders ?? []) + folders).sorted() }
        setCredentialProjections(effectiveCredentialProjections.filter { $0.id != credentialID })
        if let taskID, declines(credentialID, for: taskID) { return }
        // The IDs share one task. Those of another task's copy are not kept.
        let kept = credentialsDeclinedInTask == taskID ? declinedCredentialIDs ?? [] : []
        declinedCredentialIDs = Set(kept + [credentialID]).sorted()
        credentialsDeclinedInTask = taskID
    }

    /// Carries over what the person declined for `taskID` in the environment
    /// this one replaces. A task moved to another container is the same task.
    public mutating func keepDeclines(of replaced: WorkspaceExecutionEnvironment, for taskID: UUID) {
        for credentialID in replaced.declinedCredentialIDs ?? [] where replaced.declines(credentialID, for: taskID) {
            decline(credentialID, onlyIn: replaced.credentialsDeclinedInTask)
            let folders = Set((declinedCredentialFolders ?? []) + (replaced.declinedCredentialFolders ?? []))
            declinedCredentialFolders = folders.isEmpty ? nil : folders.sorted()
        }
    }

    /// Takes the connected credentials of an earlier version of this
    /// environment, with every no and the task it was said in.
    public mutating func takeCredentialChoices(of earlier: WorkspaceExecutionEnvironment) {
        setCredentialProjections(earlier.effectiveCredentialProjections)
        declinedCredentialIDs = earlier.declinedCredentialIDs
        credentialsDeclinedInTask = earlier.credentialsDeclinedInTask
        declinedCredentialFolders = earlier.declinedCredentialFolders
    }

    /// Takes back every no to this credential.
    public mutating func allowAgain(_ credentialID: String) {
        declinedCredentialIDs?.removeAll { $0 == credentialID }
        guard declinedCredentialIDs?.isEmpty != false else { return }
        declinedCredentialIDs = nil
        credentialsDeclinedInTask = nil
        declinedCredentialFolders = nil
    }

    public init(
        version: Int = WorkspaceExecutionEnvironment.currentSchemaVersion,
        id: String,
        kind: ExecutionEnvironmentKind,
        displayName: String,
        sourcePath: String? = nil,
        image: String? = nil,
        imageDigest: String? = nil,
        dockerfilePath: String? = nil,
        composeFilePath: String? = nil,
        composeService: String? = nil,
        containerName: String? = nil,
        runtimeExecutablePath: String? = nil,
        providerPlacement: ExecutionEnvironmentProviderPlacement? = nil,
        containerWorkingDirectory: String = "/workspace",
        mounts: [ExecutionEnvironmentMount] = [],
        environmentKeyAllowlist: [String] = [],
        networkMode: String = "bridge",
        user: String? = nil,
        privileged: Bool = false,
        allowCredentialEnvironment: Bool = false,
        credentialProjections: [ExecutionEnvironmentCredentialProjection] = [],
        configFingerprint: String? = nil,
        buildTarget: String? = nil,
        buildContextPath: String? = nil,
        buildArguments: [String: String] = [:],
        namedVolumes: [ExecutionEnvironmentNamedVolume] = [],
        containerVariables: [String: String] = [:],
        unsetContainerVariables: [String] = [],
        setupCommands: [ExecutionEnvironmentSetupCommand] = [],
        leftOutItems: [ExecutionEnvironmentLeftOutItem] = [],
        companionServices: [ExecutionEnvironmentCompanionService] = [],
        definitionFiles: [String] = [],
        featureBuild: ExecutionEnvironmentFeatureBuild? = nil
    ) {
        self.version = version
        self.id = id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "host" : id
        self.kind = kind
        self.displayName = displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? kind.rawValue : displayName
        self.sourcePath = Self.cleanPath(sourcePath)
        self.image = Self.cleanString(image)
        self.imageDigest = Self.cleanString(imageDigest)
        self.dockerfilePath = Self.cleanPath(dockerfilePath)
        self.composeFilePath = Self.cleanPath(composeFilePath)
        self.composeService = Self.cleanString(composeService)
        self.containerName = Self.cleanString(containerName)
        self.runtimeExecutablePath = Self.cleanString(runtimeExecutablePath)
        self.providerPlacement = providerPlacement
        self.containerWorkingDirectory = Self.normalizedContainerPath(containerWorkingDirectory)
        self.mounts = mounts
        self.environmentKeyAllowlist = Array(Set(environmentKeyAllowlist.map(Self.cleanEnvironmentKey).filter { !$0.isEmpty })).sorted()
        self.networkMode = Self.cleanString(networkMode) ?? "bridge"
        self.user = Self.cleanString(user)
        self.privileged = privileged
        self.allowCredentialEnvironment = allowCredentialEnvironment
        self.credentialProjections = Self.normalizedCredentialProjections(credentialProjections)
        self.configFingerprint = Self.cleanString(configFingerprint)
        self.buildTarget = Self.cleanString(buildTarget)
        self.buildContextPath = Self.cleanPath(buildContextPath)
        self.buildArguments = buildArguments.isEmpty ? nil : buildArguments
        self.namedVolumes = namedVolumes.isEmpty ? nil : namedVolumes
        let variables = containerVariables.filter { Self.cleanEnvironmentKey($0.key) == $0.key }
        self.containerVariables = variables.isEmpty ? nil : variables
        let unset = Set(unsetContainerVariables.filter { !$0.isEmpty && Self.cleanEnvironmentKey($0) == $0 }).sorted()
        self.unsetContainerVariables = unset.isEmpty ? nil : unset
        self.setupCommands = setupCommands.isEmpty ? nil : setupCommands
        self.leftOutItems = leftOutItems.isEmpty ? nil : leftOutItems
        self.companionServices = companionServices.isEmpty ? nil : companionServices
        self.definitionFiles = definitionFiles.isEmpty ? nil : definitionFiles
        self.featureBuild = featureBuild
    }

    public static var host: WorkspaceExecutionEnvironment {
        WorkspaceExecutionEnvironment(
            id: "host",
            kind: .host,
            displayName: "Host",
            containerWorkingDirectory: ""
        )
    }

    public var isHost: Bool { kind == .host }
    public var isContainerized: Bool { kind.isContainerized }
    public var effectiveProviderPlacement: ExecutionEnvironmentProviderPlacement {
        guard isContainerized else { return .host }
        return providerPlacement ?? .host
    }
    public var providerRunsInsideContainer: Bool {
        isContainerized && effectiveProviderPlacement == .container
    }
    public var workspaceCommandsRunInsideContainer: Bool {
        isContainerized && effectiveProviderPlacement == .host
    }
    public var workspaceCommandPlacement: String {
        isContainerized ? "docker" : "host"
    }
    public var workspaceShellRoute: String {
        guard isContainerized else { return "native_host" }
        return workspaceCommandsRunInsideContainer ? "astra_workspace_mcp" : "provider_inside_container"
    }
    public var effectiveCredentialProjections: [ExecutionEnvironmentCredentialProjection] {
        Self.normalizedCredentialProjections(credentialProjections ?? []) ?? []
    }

    public var signatureFingerprint: String {
        var parts = [
            "v=\(version)",
            "id=\(id)",
            "kind=\(kind.rawValue)",
            "source=\(sourcePath ?? "")",
            "image=\(image ?? "")",
            "digest=\(imageDigest ?? "")",
            "dockerfile=\(dockerfilePath ?? "")",
            "compose=\(composeFilePath ?? "")",
            "service=\(composeService ?? "")",
            "container=\(containerName ?? "")",
            "exe=\(runtimeExecutablePath ?? "")",
            "provider=\(effectiveProviderPlacement.rawValue)",
            "workdir=\(containerWorkingDirectory)",
            "mounts=\(mounts.map { "\($0.role.rawValue):\($0.access.rawValue):\($0.hostPath)=\($0.containerPath)" }.sorted().joined(separator: ","))",
            "env=\(environmentKeyAllowlist.joined(separator: ","))",
            "network=\(networkMode)",
            "user=\(user ?? "")",
            "privileged=\(privileged)",
            "credentials=\(allowCredentialEnvironment)",
            "credential_projections=\(credentialProjectionFingerprint)",
            "config=\(configFingerprint ?? "")"
        ]
        if let definitionFieldsDigest { parts.append("definition=\(definitionFieldsDigest)") }
        return parts.joined(separator: "\u{1f}")
    }

    public mutating func setCredentialProjections(_ projections: [ExecutionEnvironmentCredentialProjection]) {
        credentialProjections = Self.normalizedCredentialProjections(projections)
    }

    private static func cleanString(_ value: String?) -> String? {
        let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func cleanPath(_ value: String?) -> String? {
        guard let value = cleanString(value) else { return nil }
        return WorkspacePathPresentation.standardizedPath(value)
    }

    private static func cleanEnvironmentKey(_ value: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.range(of: #"^[A-Za-z_][A-Za-z0-9_]*$"#, options: .regularExpression) != nil else {
            return ""
        }
        return trimmed
    }

    private static func normalizedContainerPath(_ path: String) -> String {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let prefixed = trimmed.hasPrefix("/") ? trimmed : "/\(trimmed)"
        return URL(fileURLWithPath: prefixed).standardizedFileURL.path
    }

    private static func normalizedCredentialProjections(
        _ projections: [ExecutionEnvironmentCredentialProjection]
    ) -> [ExecutionEnvironmentCredentialProjection]? {
        var byID: [String: ExecutionEnvironmentCredentialProjection] = [:]
        for projection in projections {
            guard let sanitized = projection.sanitizedForRuntime(),
                  !sanitized.id.isEmpty,
                  !sanitized.hostPath.isEmpty,
                  !sanitized.containerPath.isEmpty else {
                continue
            }
            byID[sanitized.id] = sanitized
        }
        let normalized = byID.values.sorted { $0.id < $1.id }
        return normalized.isEmpty ? nil : normalized
    }

    private var credentialProjectionFingerprint: String {
        effectiveCredentialProjections
            .map {
                let envKeys = $0.environment.keys.sorted().joined(separator: "|")
                return "\($0.id):\($0.kind.rawValue):\($0.access.rawValue):\($0.hostPath)=\($0.containerPath):env=\(envKeys)"
            }
            .joined(separator: ",")
    }
}

public enum ExecutionEnvironmentStore {
    public static func encode(_ environment: WorkspaceExecutionEnvironment?) -> String? {
        guard let environment else { return nil }
        // Host is saved as nothing, except for the container it remembers.
        guard !environment.isHost else { return encodeHost(remembering: decode(environment.previousContainerJSON)) }
        return encodeRaw(environment)
    }

    /// What a task or a run keeps. It never needs the container the workspace
    /// used before.
    public static func encodeSnapshot(_ environment: WorkspaceExecutionEnvironment?) -> String? {
        var environment = environment ?? .host
        environment.previousContainerJSON = nil
        return encodeRaw(environment)
    }

    /// A workspace that goes back to Host and remembers its container.
    public static func encodeHost(remembering container: WorkspaceExecutionEnvironment?) -> String? {
        guard let container, container.isContainerized else { return nil }
        var host = WorkspaceExecutionEnvironment.host
        host.previousContainerJSON = encodeSnapshot(container)
        return encodeRaw(host)
    }

    /// The container a workspace uses, or used before it went back to Host.
    public static func container(in json: String?) -> WorkspaceExecutionEnvironment? {
        let environment = decode(json)
        if environment.isContainerized { return environment }
        let previous = decode(environment.previousContainerJSON)
        return previous.isContainerized ? previous : nil
    }

    private static func encodeRaw(_ environment: WorkspaceExecutionEnvironment) -> String? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(environment) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    public static func decode(_ json: String?) -> WorkspaceExecutionEnvironment {
        guard let json,
              !json.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let data = json.data(using: .utf8),
              let decoded = try? JSONDecoder().decode(WorkspaceExecutionEnvironment.self, from: data) else {
            return .host
        }
        return decoded
    }
}

public struct ExecutionEnvironmentPathMapper: Equatable, Sendable {
    public var mounts: [ExecutionEnvironmentMount]

    public init(mounts: [ExecutionEnvironmentMount]) {
        self.mounts = mounts
            .filter { !$0.hostPath.isEmpty && !$0.containerPath.isEmpty }
            .sorted { $0.containerPath.count > $1.containerPath.count }
    }

    public var isEmpty: Bool { mounts.isEmpty }

    public func hostPath(forContainerPath path: String) -> String? {
        let normalized = normalizedAbsolutePath(path)
        guard !normalized.isEmpty else { return nil }
        for mount in mounts {
            if normalized == mount.containerPath {
                return mount.hostPath
            }
            let prefix = mount.containerPath + "/"
            if normalized.hasPrefix(prefix) {
                let suffix = String(normalized.dropFirst(prefix.count))
                return (mount.hostPath as NSString).appendingPathComponent(suffix)
            }
        }
        return nil
    }

    public func containerPath(forHostPath path: String) -> String? {
        let normalized = WorkspacePathPresentation.standardizedPath(path)
        guard !normalized.isEmpty else { return nil }
        // A folder mounted twice is worked on at its host path; see the
        // submodule layout in `DockerExecutionPlanner.mountPlan`.
        let hostSorted = mounts.sorted {
            ($0.hostPath.count, $0.hostPath == $0.containerPath ? 1 : 0)
                > ($1.hostPath.count, $1.hostPath == $1.containerPath ? 1 : 0)
        }
        for mount in hostSorted {
            if normalized == mount.hostPath {
                return mount.containerPath
            }
            let prefix = mount.hostPath + "/"
            if normalized.hasPrefix(prefix) {
                let suffix = String(normalized.dropFirst(prefix.count))
                return (mount.containerPath as NSString).appendingPathComponent(suffix)
            }
        }
        return nil
    }

    private func normalizedAbsolutePath(_ path: String) -> String {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("/") else { return "" }
        return URL(fileURLWithPath: trimmed).standardizedFileURL.path
    }
}
