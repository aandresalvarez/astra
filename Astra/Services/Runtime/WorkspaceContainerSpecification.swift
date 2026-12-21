import CryptoKit
import Foundation
import ASTRACore
import ASTRAPersistence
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
        /// The setup this container runs, or this image holds.
        static let setup = "com.coral.astra.setup"
    }

    var configuration: WorkspaceToolConfiguration
    var environment: WorkspaceExecutionEnvironment
    var checkoutPath: String
    var isCheckoutReadOnly: Bool
    var volumes: [DockerWorkspaceContainerStart.Volume]
    /// Every volume the definition names, with those this run cannot have.
    private var definedVolumes: [DockerWorkspaceContainerStart.Volume]
    /// Where setup commands run: the folder the definition describes.
    var setupDirectory: String
    var app: String
    /// Host folders of the project, the checkout first.
    private var projectFolders: [String]
    /// Folders in the container that show as empty.
    private(set) var hiddenPaths: [String] = []

    var containerName: String { configuration.containerName }
    var createCommands: [ExecutionEnvironmentSetupCommand] {
        (environment.setupCommands ?? []).filter { $0.phase == .create }
    }
    /// The project wrote these and nobody is asked before they run, so they do
    /// not run beside a credential. The owner decided this on 2026-12-21.
    static func leavesOutStartCommands(_ environment: WorkspaceExecutionEnvironment) -> Bool {
        !environment.effectiveCredentialProjections.isEmpty && environment.setupCommands?.contains { $0.phase == .start } == true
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
        projectFolders: [String] = [],
        fileManager: FileManager = .default
    ) {
        guard let name = DockerWorkspaceMCPProjection.containerName(for: environment, taskID: taskID, app: app),
              let image = environment.image?.trimmingCharacters(in: .whitespacesAndNewlines), !image.isEmpty else { return nil }
        let mounts = environment.mounts
        let workdir = ExecutionEnvironmentPathMapper(mounts: mounts).containerPath(forHostPath: currentDirectory)
            ?? environment.containerWorkingDirectory
        self.app = app
        let checkout = Self.path(currentDirectory)
        checkoutPath = checkout
        self.projectFolders = [checkout] + projectFolders.map(Self.path)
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
        definedVolumes = defined
        volumes = defined.filter { volume in
            !mounts.contains { $0.containerPath == volume.containerPath }
                && Self.canHold(volume.containerPath, in: mounts, fileManager: fileManager)
        }
        configuration = WorkspaceToolConfiguration(
            dockerExecutable: "docker",
            image: image,
            containerName: name,
            workdir: workdir,
            network: environment.networkMode,
            taskID: taskID.uuidString,
            runID: "",
            mounts: mounts.map {
                WorkspaceDockerMount(
                    hostPath: $0.hostPath, containerPath: $0.containerPath, access: $0.access.rawValue, role: $0.role.rawValue
                )
            },
            containerEnvironment: DockerExecutionPlanner.credentialProjectionEnvironment(environment: environment),
            projectEnvironment: environment.containerVariables ?? [:]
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
        return Self.digest(DockerWorkspaceContainerStart.createArguments(
            configuration: configuration, imagePATH: nil, user: self.environment.user, volumes: volumes
        ) + environment + createCommands.flatMap(\.arguments))
    }

    /// One setup of one checkout. The tasks that share both share the result.
    func setupKey(imageID: String) -> String {
        let variables = configuration.projectEnvironment.map { "\($0.key)=\($0.value)" }.sorted()
        return String(Self.digest(
            [app, imageID, checkoutPath, setupDirectory, environment.user ?? ""] + variables
                + definedVolumes.map { "\($0.name):\($0.containerPath)" } + createCommands.flatMap { [$0.group] + $0.arguments }
        ).prefix(16))
    }

    var labels: [String: String] {
        ["com.coral.astra.workspace_executor": "true", Label.app: app, Label.checkout: checkoutPath]
    }

    /// The container that runs the project's setup. It has what belongs to the
    /// checkout and nothing of the task's: no output folder, no credentials, no
    /// attached files. Other tasks start from its result, and nobody is asked
    /// before it runs, so a mount an imported workspace brought along counts
    /// only when it is a folder of the project. What ASTRA adds goes below a
    /// folder of its own, which no definition can know about.
    func forSetup(name: String, fileManager: FileManager = .default) -> WorkspaceContainerSpecification {
        var setup = self
        let roots = [configuration.workdir, setupDirectory]
        func isInside(_ path: String, _ folder: String) -> Bool { path == folder || path.hasPrefix(folder + "/") }
        let mounts = configuration.mounts.filter { mount in
            mount.role != ExecutionEnvironmentMountRole.taskFolder.rawValue
                && mount.role != ExecutionEnvironmentMountRole.credential.rawValue
                && (!mount.containerPath.hasPrefix("/mnt/astra/") || roots.contains { isInside(mount.containerPath, $0) })
                && projectFolders.contains { isInside(Self.path(mount.hostPath), $0) }
        }
        // A workspace keeps its tasks' files below its own folder, which can be
        // the checkout, and a credential can be there too. Docker would make a
        // missing folder on the Mac.
        let private_ = [ExecutionEnvironmentMountRole.taskFolder.rawValue, ExecutionEnvironmentMountRole.credential.rawValue]
        let taskStorage = (projectFolders.flatMap { [WorkspaceFileLayout.taskRoot(for: $0)] + Self.legacyTaskFolders(in: $0, fileManager) }
            + configuration.mounts.filter { private_.contains($0.role) }.map { Self.path($0.hostPath) })
            .filter { fileManager.fileExists(atPath: $0) }
        setup.hiddenPaths = Set(mounts.flatMap { mount in
            let host = Self.path(mount.hostPath)
            return taskStorage.filter { isInside($0, host) }.map { mount.containerPath + $0.dropFirst(host.count) }
        }).sorted()
        setup.configuration = WorkspaceToolConfiguration(
            dockerExecutable: configuration.dockerExecutable, image: configuration.image, containerName: name,
            workdir: setupDirectory, network: configuration.network, taskID: "", runID: "",
            mounts: mounts,
            projectEnvironment: configuration.projectEnvironment
        )
        return setup
    }

    /// Where older versions kept task files: `tasks/<first eight of the id>`.
    /// A project can have a `tasks` folder of its own, so only what is named
    /// like a task is hidden, or all of it when nothing else is there.
    private static func legacyTaskFolders(in folder: String, _ fileManager: FileManager) -> [String] {
        let root = WorkspaceFileLayout.legacyTaskRoot(for: folder)
        let children = ((try? fileManager.contentsOfDirectory(atPath: root)) ?? []).filter { !$0.hasPrefix(".") }
        let tasks = children.filter { name in
            var isDirectory: ObjCBool = false
            return name.count == 8 && name.allSatisfy(\.isHexDigit)
                && fileManager.fileExists(atPath: root + "/" + name, isDirectory: &isDirectory) && isDirectory.boolValue
        }
        guard !tasks.isEmpty else { return [] }
        return tasks.count == children.count ? [root] : tasks.map { root + "/" + $0 }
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
