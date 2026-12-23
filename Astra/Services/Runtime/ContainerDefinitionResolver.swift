import CryptoKit
import Foundation
import ASTRACore

/// One container environment a project's files define.
struct ResolvedContainerDefinition: Equatable, Sendable {
    var environment: WorkspaceExecutionEnvironment
    /// Why this definition cannot be used, in words a person can act on.
    /// `nil` when ASTRA can get its image and run commands in it.
    var issue: String?

    var isUsable: Bool { issue == nil }
}

enum ContainerDefinitionFingerprint {
    /// Joined with each part's length, so two different lists never hash alike.
    static func digest(_ parts: [String]) -> String {
        var hash = SHA256()
        for part in parts { hash.update(data: Data("\(part.utf8.count):\(part)".utf8)) }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func content(_ files: [Data]) -> String {
        var hash = SHA256()
        for file in files {
            hash.update(data: Data("\(file.count):".utf8))
            hash.update(data: file)
        }
        return "sha256:" + hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static let tagPrefix = "def-"

    /// `astra-<folder>:def-<digest>`. Everything that decides what the image
    /// holds is in the tag, so a changed definition is a new image and a task
    /// pinned to the old one keeps it. The folder is in it too: two projects
    /// in folders of the same name may carry the same Dockerfile.
    static func image(
        folder: String, fingerprint: String, target: String?, context: String, arguments: [String: String],
        features: String? = nil
    ) -> String {
        // With features in it, the image is another one than without, and
        // another one for another image under them or another user to set up.
        let parts = [fingerprint, folder, target ?? "", context]
            + arguments.sorted { $0.key < $1.key }.flatMap { [$0.key, $0.value] }
            + (features.map { ["features", $0] } ?? [])
        return DockerWorkspaceDiscoveryService.generatedImageName(for: folder) + ":" + tagPrefix + digest(parts).prefix(16)
    }

    /// Whether a tag was made by `image(…)`. Such an image is offered through
    /// its definition, which knows where its checkout goes, and never as a
    /// plain image found by name.
    static func isDefinitionTag(_ tag: String) -> Bool {
        tag.hasPrefix(tagPrefix) && tag.count == tagPrefix.count + 16
            && tag.dropFirst(tagPrefix.count).allSatisfy(\.isHexDigit)
    }
}

/// Finds the container a project defines for itself and reads it.
///
/// The order is fixed: a dev container definition, then a `Dockerfile` or
/// `Containerfile` at the folder's root. Compose files are not read here yet;
/// `DockerWorkspaceDiscoveryService` still reports them as detected.
///
/// The result says what a project asked for and did not get
/// (`leftOutItems`). Nothing a file says can widen ASTRA's boundary: the
/// resolver never sets `privileged`, a network mode or a host mount.
enum ContainerDefinitionResolver {
    static let dockerfileNames = ["Dockerfile", "Containerfile"]
    private static let maximumFileSize = 1_048_576

    /// Every definition of one workspace folder, the one to use first. A
    /// Dockerfile is listed only when no dev container definition is usable.
    ///
    /// `featureTool` says whether the dev container build tool is installed,
    /// which decides whether a definition's features are built into its image
    /// or left out. Nil looks for the tool.
    static func definitions(
        folder: String,
        title: String,
        fileManager: FileManager = .default,
        hostEnvironment: [String: String] = ProcessInfo.processInfo.environment,
        featureTool: Bool? = nil
    ) -> [ResolvedContainerDefinition] {
        let folder = WorkspacePathPresentation.standardizedPath(folder)
        let files = devContainerFiles(in: folder, fileManager: fileManager)
        let devContainers = files.map {
            devContainer(
                at: $0, folder: folder, title: title, isOnlyOne: files.count == 1,
                fileManager: fileManager, hostEnvironment: hostEnvironment, featureTool: featureTool
            )
        }
        if devContainers.contains(where: \.isUsable) {
            return devContainers.filter(\.isUsable) + devContainers.filter { !$0.isUsable }
        }
        return devContainers + [plainDockerfile(folder: folder, title: title, fileManager: fileManager)].compactMap { $0 }
    }

    /// The three places the dev container format allows, in its own order.
    static func devContainerFiles(in folder: String, fileManager: FileManager = .default) -> [String] {
        let directory = (folder as NSString).appendingPathComponent(".devcontainer")
        let named = ((try? fileManager.contentsOfDirectory(atPath: directory)) ?? []).sorted()
            .map { ((directory as NSString).appendingPathComponent($0) as NSString).appendingPathComponent("devcontainer.json") }
        let paths = [
            (directory as NSString).appendingPathComponent("devcontainer.json"),
            (folder as NSString).appendingPathComponent(".devcontainer.json")
        ] + named
        return paths.filter { isFile($0, fileManager: fileManager) }
    }

    // MARK: - Dockerfile

    private static func plainDockerfile(
        folder: String, title: String, fileManager: FileManager
    ) -> ResolvedContainerDefinition? {
        guard let written = dockerfileNames
            .map({ (folder as NSString).appendingPathComponent($0) })
            .first(where: { isFile($0, fileManager: fileManager) }) else { return nil }
        // A link may lead out of the folder; see the dev container's build.
        let isOwn = isInside(written, folder)
        let dockerfile = isOwn ? followingLinks(written) : written
        let contents = isOwn ? read(dockerfile, fileManager: fileManager) : nil
        let fingerprint = contents.map { ContainerDefinitionFingerprint.content([$0]) }
        return ResolvedContainerDefinition(
            environment: WorkspaceExecutionEnvironment(
                id: identifier("dockerfile", path: written, fingerprint: fingerprint),
                kind: .dockerfile,
                displayName: "\(title) Dockerfile",
                sourcePath: folder,
                image: fingerprint.map {
                    ContainerDefinitionFingerprint.image(
                        folder: folder, fingerprint: $0, target: nil, context: folder, arguments: [:]
                    )
                },
                dockerfilePath: dockerfile,
                // The image's own working directory takes its place once the
                // image exists: `DockerImageWorkspacePathService`.
                containerWorkingDirectory: ContainerWorkspacePath.fallback,
                configFingerprint: fingerprint,
                buildContextPath: folder
            ),
            issue: fingerprint == nil ? "ASTRA could not read \((written as NSString).lastPathComponent) inside this workspace folder." : nil
        )
    }

    // MARK: - Dev container

    private static func devContainer(
        at path: String,
        folder: String,
        title: String,
        isOnlyOne: Bool,
        fileManager: FileManager,
        hostEnvironment: [String: String],
        featureTool: Bool?
    ) -> ResolvedContainerDefinition {
        func unusable(_ issue: String, fingerprint: String? = nil, leftOut: [ExecutionEnvironmentLeftOutItem] = [])
            -> ResolvedContainerDefinition {
            ResolvedContainerDefinition(
                environment: WorkspaceExecutionEnvironment(
                    id: identifier("devcontainer", path: path, fingerprint: fingerprint),
                    kind: .devcontainer,
                    displayName: "\(title) Dev Container",
                    sourcePath: folder,
                    configFingerprint: fingerprint,
                    leftOutItems: leftOut
                ),
                issue: issue
            )
        }

        guard let data = read(path, fileManager: fileManager), let text = String(data: data, encoding: .utf8) else {
            return unusable("ASTRA could not read the dev container file.")
        }
        guard let file = try? DevContainerFile(
            text: text, workspaceFolder: folder, definitionPath: path, hostEnvironment: hostEnvironment
        ) else {
            return unusable(
                "The dev container file is not valid JSON.", fingerprint: ContainerDefinitionFingerprint.content([data])
            )
        }
        var files = [data]
        var fingerprint = ContainerDefinitionFingerprint.content(files)
        func stop(_ issue: String) -> ResolvedContainerDefinition {
            unusable(issue, fingerprint: fingerprint, leftOut: file.leftOut)
        }
        if case .compose = file.source {
            return stop("The dev container file names a Compose service, which ASTRA does not run yet.")
        }
        if let reason = file.blockedReason { return stop(reason) }
        guard let written = file.workspacePath, let workspacePath = ContainerWorkspacePath.normalized(written) else {
            return stop("The dev container file puts the workspace at \(file.workspacePath ?? "an unknown path"), where ASTRA cannot mount it.")
        }

        var image: String
        var dockerfile: String?
        var context: String?
        var build: DevContainerFile.Build?
        switch file.source {
        case .compose, .none:
            return stop("The dev container file names no image and no Dockerfile.")
        case .image(let name):
            image = name
            guard DockerExecutionPlanner.isSafeDockerImageReference(image) else {
                return stop("\"\(image)\" is not an image name ASTRA can use.")
            }
        case .build(let request):
            let base = (path as NSString).deletingLastPathComponent
            // Where links lead now, so that moving a link later does not move
            // the build. `DockerImageBuildService` checks once more.
            let dockerfilePath = followingLinks(resolve(request.dockerfile, from: base))
            let contextPath = followingLinks(resolve(request.context, from: base))
            // Everything in the context can end up in the image, so a project
            // file must not be able to point it at the rest of this Mac.
            guard isInside(dockerfilePath, folder), isInside(contextPath, folder) else {
                return stop("The build uses files outside this workspace folder. Add the folder that holds them as the workspace folder.")
            }
            guard let contents = read(dockerfilePath, fileManager: fileManager) else {
                return stop("The dev container file names a Dockerfile that is not there: \(request.dockerfile).")
            }
            if let target = request.target, !isStageName(target) {
                return stop("\"\(target)\" is not a build stage name.")
            }
            files.append(contents)
            fingerprint = ContainerDefinitionFingerprint.content(files)
            image = ContainerDefinitionFingerprint.image(
                folder: folder, fingerprint: fingerprint, target: request.target, context: contextPath,
                arguments: request.arguments
            )
            dockerfile = dockerfilePath
            context = contextPath
            build = request
        }

        var leftOut = file.leftOut
        var featureBuild: ExecutionEnvironmentFeatureBuild?
        if let features = file.features {
            let lock = featureLockfile(beside: path, folder: folder, fileManager: fileManager)
            let plan = DevContainerFeatureBuild(
                image: image,
                features: ExecutionEnvironmentFeatureBuild(
                    baseImage: dockerfile == nil ? image : nil, features: features.json,
                    installOrder: features.installOrder, lockfilePath: lock?.path,
                    remoteUser: features.remoteUser, containerUser: features.containerUser
                ),
                dockerfilePath: dockerfile, contextPath: context, target: build?.target, arguments: build?.arguments ?? [:]
            )
            if !(featureTool ?? (DevContainerBuildTool.locate(outside: folder) != nil)) {
                leftOut.append(.init(
                    item: "Features \(features.summary)",
                    reason: "The dev container build tool is not installed on this Mac, so the tools these features add are missing. "
                        + "Install it with `\(DevContainerBuildTool.installCommand)`. ASTRA then offers this container with its features."
                ))
            } else if plan.definition == nil {
                leftOut.append(.init(
                    item: "Features \(features.summary)",
                    reason: "The definition still holds `${…}` text after ASTRA filled in what it fills in. The build tool would fill in the rest "
                        + "from this Mac, so ASTRA does not hand it the definition, and the tools these features add are missing."
                ))
            } else {
                // The image is ASTRA's own build from here on, also when the
                // definition names a ready-made image for the features to go on.
                if let lock { files.append(lock.contents) }
                fingerprint = ContainerDefinitionFingerprint.content(files)
                image = ContainerDefinitionFingerprint.image(
                    folder: folder, fingerprint: fingerprint, target: build?.target, context: context ?? "",
                    arguments: build?.arguments ?? [:], features: plan.features.identity
                )
                featureBuild = plan.features
            }
        }

        var environment = WorkspaceExecutionEnvironment(
            id: "",
            kind: .devcontainer,
            // With several, the file's own name is what tells them apart.
            displayName: isOnlyOne ? "\(title) Dev Container" : "\(title) \(file.name ?? folderName(of: path))",
            sourcePath: folder,
            image: image,
            dockerfilePath: dockerfile,
            containerWorkingDirectory: workspacePath,
            user: file.user,
            configFingerprint: fingerprint,
            buildTarget: build?.target,
            buildContextPath: context,
            buildArguments: build?.arguments ?? [:],
            namedVolumes: file.volumes,
            containerVariables: file.variables,
            setupCommands: file.setupCommands,
            leftOutItems: leftOut,
            featureBuild: featureBuild
        )
        environment.id = identifier("devcontainer", path: path, fingerprint: resolvedFingerprint(environment))
        return ResolvedContainerDefinition(environment: environment, issue: nil)
    }

    /// The files plus what their substitutions became. The same file gives
    /// other build arguments or variables when a value it copies from this Mac
    /// changes, and that is another environment too. How it is described is not.
    private static func resolvedFingerprint(_ environment: WorkspaceExecutionEnvironment) -> String? {
        var identity = environment
        identity.displayName = ""
        identity.leftOutItems = nil
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return (try? encoder.encode(identity)).map { ContainerDefinitionFingerprint.content([$0]) }
    }

    // MARK: - Files

    /// The lock file the dev container tools keep beside a definition. It pins
    /// each feature to the version that was installed, so it is part of what
    /// the image is made from. One that leads out of the folder is not read.
    private static func featureLockfile(
        beside definition: String, folder: String, fileManager: FileManager
    ) -> (path: String, contents: Data)? {
        let name = (definition as NSString).lastPathComponent.hasPrefix(".") ? ".devcontainer-lock.json" : "devcontainer-lock.json"
        let written = ((definition as NSString).deletingLastPathComponent as NSString).appendingPathComponent(name)
        guard isFile(written, fileManager: fileManager), isInside(written, folder),
              let contents = read(followingLinks(written), fileManager: fileManager) else { return nil }
        return (followingLinks(written), contents)
    }

    /// A changed definition is a different environment, so a workspace or a
    /// task that saved the earlier one keeps it until someone moves it.
    private static func identifier(_ kind: String, path: String, fingerprint: String?) -> String {
        guard let digest = fingerprint?.split(separator: ":").last else { return "\(kind):\(path)" }
        return "\(kind):\(path)#\(digest.prefix(12))"
    }

    private static func folderName(of path: String) -> String {
        let folder = ((path as NSString).deletingLastPathComponent as NSString).lastPathComponent
        return folder == ".devcontainer" || (path as NSString).lastPathComponent == ".devcontainer.json"
            ? "Dev Container" : folder
    }

    private static func resolve(_ path: String, from base: String) -> String {
        WorkspacePathPresentation.standardizedPath(
            path.hasPrefix("/") ? path : (base as NSString).appendingPathComponent(path)
        )
    }

    private static func followingLinks(_ path: String) -> String {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().path
    }

    /// Judged after following symlinks, as Docker will.
    private static func isInside(_ path: String, _ folder: String) -> Bool {
        let path = followingLinks(path)
        let folder = followingLinks(folder)
        return path == folder || path.hasPrefix(folder + "/")
    }

    private static func isStageName(_ name: String) -> Bool {
        name.range(of: #"^[A-Za-z0-9][A-Za-z0-9_.-]*$"#, options: .regularExpression) != nil
    }

    private static func isFile(_ path: String, fileManager: FileManager) -> Bool {
        var isDirectory = ObjCBool(false)
        return fileManager.fileExists(atPath: path, isDirectory: &isDirectory) && !isDirectory.boolValue
    }

    private static func read(_ path: String, fileManager: FileManager) -> Data? {
        guard let size = (try? fileManager.attributesOfItem(atPath: (path as NSString).resolvingSymlinksInPath))?[.size] as? NSNumber,
              size.intValue <= maximumFileSize else { return nil }
        return fileManager.contents(atPath: path)
    }
}
