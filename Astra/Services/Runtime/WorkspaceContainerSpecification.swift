import CryptoKit
import Foundation
import ASTRACore
import ASTRAModels
import WorkspaceToolSupport

/// The container a task's project commands need, worked out from its launch
/// plan and nothing else. Docker holds the state; this says what it should be.
struct WorkspaceContainerSpecification: Equatable, Sendable {
    /// Marks on what ASTRA makes in Docker, so that it recognises its own and
    /// never touches anything else.
    enum Label {
        /// The app and the App Support folder it works from. Several can share
        /// one Docker, and each looks after what its own tasks made.
        static let app = "com.coral.astra.app"
        static let task = "com.coral.astra.task"
        /// What the container was made from; another value means another container.
        static let plan = "com.coral.astra.plan"
        static let checkout = "com.coral.astra.checkout"
    }

    var configuration: WorkspaceToolConfiguration
    var environment: WorkspaceExecutionEnvironment
    var checkoutPath: String
    var isCheckoutReadOnly: Bool
    var volumes: [DockerWorkspaceContainerStart.Volume]
    /// Where setup commands run: the folder the definition describes.
    var setupDirectory: String
    var app: String
    /// The person said yes to this project beside the credential, and its
    /// commands are still the ones the project's own files give. Worked out
    /// from ASTRA's own record at launch, never read from the environment,
    /// which a workspace file can write.
    var runsProjectCommandsBesideCredential: Bool

    var containerName: String { configuration.containerName }
    var createCommands: [ExecutionEnvironmentSetupCommand] {
        (environment.setupCommands ?? []).filter { $0.phase == .create }
    }
    /// The project wrote its setup and start commands, so they do not run
    /// beside a credential unless the person said yes for the project
    /// (`trusted`, see `ContainerCredentialLaunchGate.runsProjectCommands`).
    static func leavesOutProjectCommands(
        _ environment: WorkspaceExecutionEnvironment, trusted: Bool = false,
        homeDirectoryPath: String = FileManager.default.homeDirectoryForCurrentUser.path
    ) -> Bool {
        !trusted && environment.setupCommands?.isEmpty == false
            && ContainerCredentialLaunchGate.reachesGoogleCredential(environment, homeDirectoryPath: homeDirectoryPath)
    }
    var leavesOutProjectCommands: Bool {
        Self.leavesOutProjectCommands(environment, trusted: runsProjectCommandsBesideCredential)
    }
    /// A command as the definition wrote it.
    static func line(_ command: ExecutionEnvironmentSetupCommand) -> String {
        command.arguments.starts(with: ["/bin/sh", "-c"]) && command.arguments.count == 3
            ? command.arguments[2] : command.arguments.joined(separator: " ")
    }
    var startCommands: [ExecutionEnvironmentSetupCommand] {
        (environment.setupCommands ?? []).filter { $0.phase == .start }
    }

    /// Nil when the run's project commands do not use a container of their own.
    init?(
        environment: WorkspaceExecutionEnvironment,
        currentDirectory: String,
        taskID: UUID,
        app: String = WorkspaceContainerSpecification.currentApp,
        runsProjectCommandsBesideCredential: Bool = false,
        fileManager: FileManager = .default
    ) {
        guard let name = DockerWorkspaceMCPProjection.containerName(for: environment, taskID: taskID, app: app),
              let image = environment.image?.trimmingCharacters(in: .whitespacesAndNewlines), !image.isEmpty else { return nil }
        let mounts = environment.mounts
        let workdir = ExecutionEnvironmentPathMapper(mounts: mounts).containerPath(forHostPath: currentDirectory)
            ?? environment.containerWorkingDirectory
        self.app = app
        self.runsProjectCommandsBesideCredential = runsProjectCommandsBesideCredential
        let checkout = Self.path(currentDirectory)
        checkoutPath = checkout
        isCheckoutReadOnly = !mounts.contains { $0.containerPath == workdir && $0.access == .readWrite }
        // A definition names paths below its own folder. When the checkout had
        // to go somewhere else, what belongs inside the checkout goes with it.
        let declared = environment.containerWorkingDirectory
        let atDeclared = mounts.first { $0.containerPath == declared }
        let describesCheckout = atDeclared.map { Self.path($0.hostPath) == checkout } ?? true
        setupDirectory = describesCheckout ? workdir : declared
        let moved = describesCheckout && workdir != declared
        func placed(_ text: String) -> String { moved ? Self.moving(text, from: declared, to: workdir) : text }
        var environment = environment
        environment.setupCommands = environment.setupCommands?.map { command in
            var command = command
            command.arguments = command.arguments.map(placed)
            return command
        }
        environment.containerVariables = environment.containerVariables?.mapValues(placed)
        self.environment = environment
        let owner = Self.digest([app, checkout]).prefix(12)
        let defined = (environment.namedVolumes ?? []).map {
            DockerWorkspaceContainerStart.Volume(name: "astra-\(owner)-\($0.name)", containerPath: placed($0.containerPath))
        }
        volumes = defined.filter { volume in
            !mounts.contains { $0.containerPath == volume.containerPath }
                && Self.canHold(volume.containerPath, in: mounts, fileManager: fileManager)
        }
        configuration = WorkspaceToolConfiguration(
            dockerExecutable: "docker",
            image: image,
            containerName: name,
            workdir: workdir,
            // A project with services beside this one gets a network of the task's own.
            network: Self.companions(of: environment).isEmpty ? environment.networkMode : Self.networkName(for: name),
            taskID: taskID.uuidString,
            runID: "",
            mounts: mounts.map {
                WorkspaceDockerMount(
                    hostPath: $0.hostPath, containerPath: $0.containerPath, access: $0.access.rawValue, role: $0.role.rawValue
                )
            },
            containerEnvironment: DockerExecutionPlanner.credentialProjectionEnvironment(environment: environment, taskID: taskID),
            projectEnvironment: environment.containerVariables ?? [:],
            unsetProjectEnvironment: environment.unsetContainerVariables ?? []
        )
    }

    /// The same text with one folder's path replaced, wherever it stands as a
    /// path of its own: not inside a longer name or below another folder.
    static func moving(_ text: String, from old: String, to new: String) -> String {
        guard old.count > 1 else { return text }
        func continuesPath(_ character: Character?) -> Bool {
            character.map { $0.isLetter || $0.isNumber || "_-.".contains($0) } ?? false
        }
        var result = ""
        var rest = text[...]
        while let found = rest.range(of: old) {
            let before = found.lowerBound == text.startIndex ? nil : text[text.index(before: found.lowerBound)]
            let after = found.upperBound == text.endIndex ? nil : text[found.upperBound]
            result += rest[..<found.lowerBound]
            result += continuesPath(before) || before == "/" || before == "}" || continuesPath(after) ? old : new
            rest = rest[found.upperBound...]
        }
        return result + rest
    }

    /// Docker makes the folder a volume goes on, which it cannot do inside a
    /// folder that is mounted read-only.
    private static func canHold(_ path: String, in mounts: [ExecutionEnvironmentMount], fileManager: FileManager) -> Bool {
        guard let parent = mounts.filter({ path.hasPrefix($0.containerPath + "/") })
            .max(by: { $0.containerPath.count < $1.containerPath.count }), parent.access == .readOnly else { return true }
        return fileManager.fileExists(atPath: parent.hostPath + path.dropFirst(parent.containerPath.count))
    }

    // MARK: - Identity

    static let currentApp: String = {
        let channel = AppChannel.current
        return "\(channel.rawValue)-\(digest([AppChannelStoragePaths.applicationSupportDirectory().path]).prefix(8))"
    }()

    /// What the container is made from. The image is named by its ID, so one
    /// that was built again under the same name counts as another.
    func planDigest(imageID: String) -> String {
        var configuration = configuration
        configuration.image = imageID
        let environment = configuration.containerEnvironment.map { "\($0.key)=\($0.value)" }.sorted()
        // A container made beside a credential before the person said yes was
        // marked ready without its setup. With the yes it is another plan, so
        // that one is replaced and the new one is set up. Plans without a
        // credential, and ones whose commands stay out, read as before.
        let setUpBesideCredential = Self.leavesOutProjectCommands(self.environment) && !leavesOutProjectCommands
        var parts = DockerWorkspaceContainerStart.createArguments(
            configuration: configuration, imagePATH: nil, user: self.environment.user, volumes: volumes,
            networkAliases: networkAliases
        ) + environment + createCommands.flatMap(\.arguments)
        if setUpBesideCredential { parts.append("commands-beside-credential") }
        return Self.digest(parts)
    }

    var labels: [String: String] {
        ["com.coral.astra.workspace_executor": "true", Label.app: app, Label.checkout: checkoutPath]
    }

    private static func path(_ path: String) -> String {
        ExecutionSandbox.canonicalize(path) ?? WorkspacePathPresentation.standardizedPath(path)
    }

    static func digest(_ parts: [String]) -> String {
        // The length first, so that no two lists read the same once joined.
        let text = parts.map { "\($0.utf8.count):\($0)" }.joined()
        return SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}
