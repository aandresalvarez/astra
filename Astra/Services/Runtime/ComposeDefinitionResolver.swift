import Foundation
import ASTRACore

/// Turns a Compose project into the environment ASTRA makes for one of its
/// services, the workspace's own, and the services that one depends on.
///
/// ASTRA starts every one of them itself and never hands the file to
/// `docker compose up`, so only what is read here reaches Docker. A service
/// that asks for what would let it act outside itself on this Mac is not
/// started: a dependency is left out and reported, and the workspace's own
/// service is not offered. What only concerns reaching the container from the
/// Mac, such as a published port, is left out and the service still runs.
enum ComposeDefinitionResolver {
    typealias LeftOut = ExecutionEnvironmentLeftOutItem

    /// In the order Compose itself looks for them.
    static let fileNames = ["compose.yaml", "compose.yml", "docker-compose.yaml", "docker-compose.yml"]

    /// The files `docker compose` would read in this folder: the first of the
    /// standard names and, beside it, its override.
    static func files(in folder: String, fileManager: FileManager = .default) -> [String] {
        func path(_ name: String) -> String { (folder as NSString).appendingPathComponent(name) }
        guard let name = fileNames.first(where: { ContainerDefinitionResolver.isFile(path($0), fileManager: fileManager) }) else {
            return []
        }
        let stem = (name as NSString).deletingPathExtension
        let overrides = ["yaml", "yml"].map { path("\(stem).override.\($0)") }
        return [path(name)] + overrides.filter { ContainerDefinitionResolver.isFile($0, fileManager: fileManager) }.prefix(1)
    }

    /// What one service gives an environment.
    struct Service {
        struct Build {
            var dockerfile: String
            var context: String
            var target: String?
            var arguments: [String: String]
            var contents: Data
        }

        /// The image to download when there is nothing to build.
        var image: String?
        var build: Build?
        /// Where the service itself mounts the workspace folder.
        var workspacePath: String?
        var user: String?
        var variables: [String: String] = [:]
        var unsetVariables: [String] = []
        var volumes: [ExecutionEnvironmentNamedVolume] = []
        var companions: [ExecutionEnvironmentCompanionService] = []
        var leftOut: [LeftOut] = []
    }

    /// Why a service cannot be the workspace's environment.
    struct Refusal: Error {
        var issue: String
        var leftOut: [LeftOut] = []
    }

    static let boundaryReason = "It would let the container act outside itself on this Mac."
    static let portsReason = "ASTRA does not open a container's ports on this Mac. The task's other services reach it by its name."

    // MARK: - A Compose file at the folder's root

    /// One definition for each service that could be the workspace's own: one
    /// that mounts the folder, or builds from it. Usually there is one.
    static func definitions(
        project: ComposeProject, files: [String], contents: [Data], folder: String, title: String,
        fileManager: FileManager = .default
    ) -> [ResolvedContainerDefinition] {
        guard let file = files.first else { return [] }
        let names = project.services.values.filter { isWorkspace($0, folder: folder) }.map(\.name).sorted()
        guard !names.isEmpty else {
            return [unusable(
                "No service in the Compose file builds from or mounts this workspace folder.",
                file: file, service: nil, contents: contents, folder: folder, title: "\(title) Compose"
            )]
        }
        let all = names.map { name -> ResolvedContainerDefinition in
            // With several, the service's name is what tells them apart.
            let displayName = names.count == 1 ? "\(title) Compose" : "\(title) Compose: \(name)"
            switch read(name, in: project, folder: folder, fileManager: fileManager) {
            case .failure(let refusal):
                return unusable(
                    refusal.issue, file: file, service: name, contents: contents, folder: folder, title: displayName,
                    leftOut: refusal.leftOut
                )
            case .success(let service):
                var environment = environment(
                    kind: .dockerCompose, displayName: displayName, folder: folder, service: service, serviceName: name,
                    files: files, contents: contents, composeFile: file,
                    workspacePath: service.workspacePath ?? ContainerWorkspacePath.fallback
                )
                environment.id = ContainerDefinitionResolver.identifier(
                    "compose", path: "\(file)@\(name)",
                    fingerprint: ContainerDefinitionResolver.resolvedFingerprint(environment)
                )
                return ResolvedContainerDefinition(environment: environment, issue: nil)
            }
        }
        return all.filter(\.isUsable) + all.filter { !$0.isUsable }
    }

    static func unusable(
        _ issue: String, file: String, service: String?, contents: [Data], folder: String, title: String,
        leftOut: [LeftOut] = []
    ) -> ResolvedContainerDefinition {
        ResolvedContainerDefinition(
            environment: WorkspaceExecutionEnvironment(
                id: ContainerDefinitionResolver.identifier(
                    "compose", path: service.map { "\(file)@\($0)" } ?? file,
                    fingerprint: contents.isEmpty ? nil : ContainerDefinitionFingerprint.content(contents)
                ),
                kind: .dockerCompose,
                displayName: title,
                sourcePath: folder,
                composeFilePath: file,
                composeService: service,
                configFingerprint: contents.isEmpty ? nil : ContainerDefinitionFingerprint.content(contents),
                leftOutItems: leftOut
            ),
            issue: issue
        )
    }

    private static func isWorkspace(_ service: ComposeService, folder: String) -> Bool {
        service.mounts.contains { $0.type == "bind" && isSame($0.source, folder) }
            || service.build.map { ContainerDefinitionResolver.isInside($0.context, folder) } ?? false
    }

    /// The environment without its identifier, which the caller makes from it.
    static func environment(
        kind: ExecutionEnvironmentKind, displayName: String, folder: String, service: Service, serviceName: String,
        files: [String], contents: [Data], composeFile: String, workspacePath: String,
        user: String? = nil, variables: [String: String] = [:], volumes: [ExecutionEnvironmentNamedVolume] = [],
        setupCommands: [ExecutionEnvironmentSetupCommand] = [], leftOut: [LeftOut] = []
    ) -> WorkspaceExecutionEnvironment {
        // The Dockerfile is part of the definition: another one is another image.
        let fingerprint = ContainerDefinitionFingerprint.content(contents + (service.build.map { [$0.contents] } ?? []))
        let image = service.build.map {
            ContainerDefinitionFingerprint.image(
                folder: folder, fingerprint: fingerprint, target: $0.target, context: $0.context, arguments: $0.arguments
            )
        } ?? service.image
        let ownVolumes = volumes.map(\.containerPath)
        return WorkspaceExecutionEnvironment(
            id: "",
            kind: kind,
            displayName: displayName,
            sourcePath: folder,
            image: image,
            dockerfilePath: service.build?.dockerfile,
            composeFilePath: composeFile,
            composeService: serviceName,
            containerWorkingDirectory: workspacePath,
            user: user ?? service.user,
            configFingerprint: fingerprint,
            buildTarget: service.build?.target,
            buildContextPath: service.build?.context,
            buildArguments: service.build?.arguments ?? [:],
            namedVolumes: service.volumes.filter { !ownVolumes.contains($0.containerPath) && $0.containerPath != workspacePath }
                + volumes,
            containerVariables: service.variables.merging(variables) { _, own in own },
            unsetContainerVariables: service.unsetVariables.filter { variables[$0] == nil },
            setupCommands: setupCommands,
            leftOutItems: leftOut + service.leftOut,
            companionServices: service.companions,
            definitionFiles: files + (service.build.map { [$0.dockerfile] } ?? [])
        )
    }

    // MARK: - One service

    /// Reads the service the workspace's commands will run in, and the
    /// services it depends on. `extra` are services a dev container
    /// definition asks to start as well.
    static func read(
        _ name: String, in project: ComposeProject, folder: String, alsoStarting extra: [String] = [],
        fileManager: FileManager = .default
    ) -> Result<Service, Refusal> {
        guard let written = project.services[name] else {
            return .failure(Refusal(issue: "The Compose file has no service called \(name)."))
        }
        guard written.boundaryRequests.isEmpty else {
            return .failure(Refusal(
                issue: "The Compose service \(name) asks for \(list(written.boundaryRequests)), which ASTRA does not give a container. "
                    + "It cannot be this workspace's environment.",
                leftOut: written.boundaryRequests.map { LeftOut(item: "Service \(name): \($0)", reason: boundaryReason) }
            ))
        }
        var service = Service(user: written.user)
        if let build = written.build {
            guard !build.hasInlineDockerfile else {
                return .failure(Refusal(issue: "The Compose service \(name) writes its Dockerfile inside the Compose file, which ASTRA does not build."))
            }
            // Where links lead now, as for a dev container's build: everything
            // in the context can end up in the image.
            let context = ContainerDefinitionResolver.followingLinks(build.context)
            let dockerfile = ContainerDefinitionResolver.followingLinks(ContainerDefinitionResolver.resolve(build.dockerfile, from: build.context))
            guard ContainerDefinitionResolver.isInside(dockerfile, folder), ContainerDefinitionResolver.isInside(context, folder) else {
                return .failure(Refusal(issue: "The Compose service \(name) builds from files outside this workspace folder. Add the folder that holds them as the workspace folder."))
            }
            guard let contents = ContainerDefinitionResolver.read(dockerfile, fileManager: fileManager) else {
                return .failure(Refusal(issue: "The Compose service \(name) names a Dockerfile that is not there: \(build.dockerfile)."))
            }
            if let target = build.target, !ContainerDefinitionResolver.isStageName(target) {
                return .failure(Refusal(issue: "\"\(target)\" is not a build stage name."))
            }
            var arguments: [String: String] = [:]
            for (key, value) in build.arguments {
                if DevContainerFile.isVariableName(key) { arguments[key] = value } else {
                    service.leftOut.append(.init(item: "Build argument \(key)", reason: "Its name is not one Docker accepts."))
                }
            }
            service.build = .init(dockerfile: dockerfile, context: context, target: build.target, arguments: arguments, contents: contents)
            if !build.otherOptions.isEmpty {
                service.leftOut.append(.init(
                    item: "Build options \(build.otherOptions.joined(separator: ", "))",
                    reason: "ASTRA builds with the stage, context and arguments only."
                ))
            }
        } else if let image = written.image {
            guard DockerExecutionPlanner.isSafeDockerImageReference(image) else {
                return .failure(Refusal(issue: "\"\(image)\" is not an image name ASTRA can use."))
            }
            service.image = image
        } else {
            return .failure(Refusal(issue: "The Compose service \(name) names no image and no build."))
        }

        for mount in written.mounts where mount.type == "bind" && isSame(mount.source, folder) && service.workspacePath == nil {
            guard let path = ContainerWorkspacePath.normalized(mount.target) else {
                return .failure(Refusal(issue: "The Compose service \(name) puts the workspace at \(mount.target), where ASTRA cannot mount it."))
            }
            service.workspacePath = path
        }
        for mount in written.mounts {
            let label = "Mount at \(mount.target)"
            switch mount.type {
            case "bind":
                if isSame(mount.source, folder) { continue }
                service.leftOut.append(DevContainerFile.leftOutBind(source: mount.source, target: mount.target, workspaceFolder: folder))
            case "volume":
                guard let path = ContainerWorkspacePath.normalized(mount.target), path != service.workspacePath else {
                    service.leftOut.append(.init(item: label, reason: "ASTRA cannot mount a volume there."))
                    continue
                }
                // A volume with no name is still kept apart from the checkout,
                // so it is named after where it goes.
                let volume = mount.source.isEmpty ? path.split(separator: "/").joined(separator: "-") : mount.source
                guard isName(volume) else {
                    service.leftOut.append(.init(item: label, reason: "The volume's name is not one Docker accepts."))
                    continue
                }
                service.volumes.removeAll { $0.containerPath == path }
                service.volumes.append(.init(name: volume, containerPath: path))
            default:
                service.leftOut.append(.init(item: label, reason: "ASTRA does not create mounts of type \(mount.type)."))
            }
        }
        service.variables = variables(of: written, in: project, prefix: "", leftOut: &service.leftOut)
        service.unsetVariables = written.unsetVariables.filter(DevContainerFile.isVariableName)
        let command = (written.entrypoint ?? []) + (written.command ?? [])
        if !command.isEmpty {
            service.leftOut.append(.init(
                item: "Command `\(clipped(command.joined(separator: " ")))`",
                reason: "ASTRA keeps the container waiting for commands instead of starting the service's own. Run it as part of the work when it is needed."
            ))
        }
        if let mode = written.networkMode, mode.hasPrefix("service:") {
            service.leftOut.append(.init(
                item: "Network of service \(mode.dropFirst("service:".count))",
                reason: "ASTRA gives each service its own place on the task's network. Reach that service by its name, not as localhost."
            ))
        } else if let mode = written.networkMode, !["bridge", "default"].contains(mode) {
            service.leftOut.append(.init(item: "Network mode \(clipped(mode))", reason: "ASTRA gives a task's containers an ordinary network."))
        }
        reportRest(of: written, prefix: "", leftOut: &service.leftOut)
        service.companions = companions(of: written, also: extra, in: project, folder: folder, leftOut: &service.leftOut)
        for name in project.unsetVariables {
            service.leftOut.append(.init(
                item: "${\(name)} in the Compose file", reason: DevContainerVariables.Unresolved.hostVariable(name).reason
            ))
        }
        return .success(service)
    }

    // MARK: - The services beside it

    private static func companions(
        of workspace: ComposeService, also extra: [String], in project: ComposeProject, folder: String,
        leftOut: inout [LeftOut]
    ) -> [ExecutionEnvironmentCompanionService] {
        // Each after the services it depends on: that is the order they start in.
        var order: [ComposeService] = []
        var seen: Set<String> = [workspace.name]
        func visit(_ name: String) {
            guard seen.insert(name).inserted, let service = project.services[name] else { return }
            if let reason = refusal(of: service) {
                leftOut.append(.init(item: "Service \(name)", reason: reason))
                return
            }
            for dependency in service.dependencies { visit(dependency.name) }
            order.append(service)
        }
        for dependency in workspace.dependencies { visit(dependency.name) }
        for name in extra {
            if project.services[name] == nil {
                leftOut.append(.init(
                    item: "Service \(clipped(name))",
                    reason: "The dev container file asks for it, and the Compose project has no such service, or its profile is not on."
                ))
            }
            visit(name)
        }
        let awaited = Set(([workspace] + order).flatMap(\.dependencies).filter(\.waitsUntilHealthy).map(\.name))
        return order.map { companion($0, waitsUntilHealthy: awaited.contains($0.name), in: project, leftOut: &leftOut) }
    }

    /// Why ASTRA does not start a service beside the workspace's own.
    private static func refusal(of service: ComposeService) -> String? {
        if !service.boundaryRequests.isEmpty {
            return "It asks for \(list(service.boundaryRequests)), which ASTRA does not give a container, so ASTRA does not start it."
        }
        guard let image = service.image else {
            return "It has to be built, and ASTRA builds only the image of the workspace's own service."
        }
        guard DockerExecutionPlanner.isSafeDockerImageReference(image) else { return "\"\(image)\" is not an image name ASTRA can use." }
        return isName(service.name) ? nil : "Its name is not one ASTRA can give a container."
    }

    private static func companion(
        _ service: ComposeService, waitsUntilHealthy: Bool, in project: ComposeProject, leftOut: inout [LeftOut]
    ) -> ExecutionEnvironmentCompanionService {
        let prefix = "Service \(service.name): "
        var volumePaths: [String] = []
        for mount in service.mounts {
            switch mount.type {
            case "volume":
                // The folder gets a volume of the service's own container.
                if let path = containerPath(mount.target) {
                    if !volumePaths.contains(path) { volumePaths.append(path) }
                } else {
                    leftOut.append(.init(item: "\(prefix)mount at \(mount.target)", reason: "ASTRA cannot mount a volume there."))
                }
            case "bind":
                leftOut.append(.init(
                    item: "\(prefix)mount at \(mount.target)",
                    reason: "ASTRA gives folders of this Mac only to the workspace's own service."
                ))
            default:
                leftOut.append(.init(item: "\(prefix)mount at \(mount.target)", reason: "ASTRA does not create mounts of type \(mount.type)."))
            }
        }
        if let mode = service.networkMode, !["bridge", "default"].contains(mode) {
            leftOut.append(.init(item: "\(prefix)network mode \(mode)", reason: "ASTRA puts every service of a task on one network of the task's own."))
        }
        let variables = variables(of: service, in: project, prefix: prefix, leftOut: &leftOut)
        reportRest(of: service, prefix: prefix, leftOut: &leftOut)
        return ExecutionEnvironmentCompanionService(
            name: service.name,
            image: service.image ?? "",
            entrypoint: service.entrypoint,
            command: service.command,
            variables: variables,
            unsetVariables: service.unsetVariables.filter(DevContainerFile.isVariableName),
            user: service.user,
            // As written, `/` too: Docker says so when it cannot use one.
            workingDirectory: service.workingDirectory,
            volumePaths: volumePaths,
            healthCheck: service.healthCheck,
            waitsUntilHealthy: waitsUntilHealthy,
            usesInit: service.usesInit
        )
    }

    // MARK: - Shared

    private static func variables(
        of service: ComposeService, in project: ComposeProject, prefix: String, leftOut: inout [LeftOut]
    ) -> [String: String] {
        var variables: [String: String] = [:]
        for (key, value) in service.environment.sorted(by: { $0.key < $1.key }) {
            if DevContainerFile.isVariableName(key) { variables[key] = value } else {
                leftOut.append(.init(item: "\(prefix)\(prefix.isEmpty ? "Variable" : "variable") \(key)", reason: "Its name is not one a shell accepts."))
            }
        }
        for name in service.unsetVariables {
            leftOut.append(.init(
                item: "\(prefix)\(prefix.isEmpty ? "Variable" : "variable") \(clipped(name))",
                reason: DevContainerVariables.Unresolved.hostVariable(clipped(name)).reason
                    + " To give it one, write it in the project's .env file."
            ))
        }
        if !service.variableFiles.isEmpty, !project.readVariableFiles {
            leftOut.append(.init(
                item: "\(prefix)\(prefix.isEmpty ? "Variable" : "variable") files",
                reason: "A variable file of this project is outside this workspace folder, so ASTRA read none of them."
            ))
        }
        return variables
    }

    /// What every service is told about: ports, secrets, and settings ASTRA
    /// does not apply.
    private static func reportRest(of service: ComposeService, prefix: String, leftOut: inout [LeftOut]) {
        func item(_ text: String) -> String { prefix.isEmpty ? text.prefix(1).uppercased() + text.dropFirst() : prefix + text }
        if !service.publishedPorts.isEmpty {
            leftOut.append(.init(item: item("published ports (\(clipped(service.publishedPorts.joined(separator: ", "))))"), reason: portsReason))
        }
        for secret in service.secrets {
            leftOut.append(.init(item: item("secret \(secret)"), reason: "ASTRA does not pass a Compose file's secrets or configs into a container."))
        }
        if !service.otherSettings.isEmpty {
            leftOut.append(.init(
                item: item("settings \(clipped(service.otherSettings.joined(separator: ", ")))"),
                reason: "ASTRA starts a service with its image, command, variables and volumes only."
            ))
        }
    }

    private static func isSame(_ path: String, _ folder: String) -> Bool {
        ContainerDefinitionResolver.followingLinks(WorkspacePathPresentation.standardizedPath(path))
            == ContainerDefinitionResolver.followingLinks(WorkspacePathPresentation.standardizedPath(folder))
    }

    private static func isName(_ name: String) -> Bool {
        name.range(of: #"^[A-Za-z0-9][A-Za-z0-9_.-]*$"#, options: .regularExpression) != nil
    }

    /// A path inside a service's own container. A `:` or `,` would change
    /// what `--volume` means.
    private static func containerPath(_ path: String) -> String? {
        guard path.hasPrefix("/"), path != "/",
              path.rangeOfCharacter(from: CharacterSet(charactersIn: ":,\"\\").union(.newlines)) == nil else { return nil }
        return URL(fileURLWithPath: path).standardizedFileURL.path
    }

    private static func list(_ words: [String]) -> String {
        words.count < 2 ? words.joined() : words.dropLast().joined(separator: ", ") + " and " + (words.last ?? "")
    }

    private static func clipped(_ text: String) -> String {
        text.count > 120 ? String(text.prefix(120)) + "…" : text
    }
}

// MARK: - The order of sources

extension ContainerDefinitionResolver {
    /// Every definition of one workspace folder, the one to use first: a dev
    /// container definition, then a Compose file at the folder's root, then a
    /// Dockerfile. A later source is listed only when no earlier one is usable.
    static func definitions(
        folder: String,
        title: String,
        fileManager: FileManager = .default,
        hostEnvironment: [String: String] = ProcessInfo.processInfo.environment,
        featureTool: Bool? = nil,
        compose: any ComposeProjectReading
    ) async -> [ResolvedContainerDefinition] {
        let folder = WorkspacePathPresentation.standardizedPath(folder)
        let files = devContainerFiles(in: folder, fileManager: fileManager)
        var found: [ResolvedContainerDefinition] = []
        for file in files {
            let composed = await composeDevContainer(
                at: file, folder: folder, title: title, isOnlyOne: files.count == 1,
                fileManager: fileManager, hostEnvironment: hostEnvironment, compose: compose
            )
            found.append(composed ?? devContainer(
                at: file, folder: folder, title: title, isOnlyOne: files.count == 1,
                fileManager: fileManager, hostEnvironment: hostEnvironment, featureTool: featureTool
            ))
        }
        if found.contains(where: \.isUsable) { return found.filter(\.isUsable) + found.filter { !$0.isUsable } }
        found += await composeFile(folder: folder, title: title, fileManager: fileManager, compose: compose)
        if found.contains(where: \.isUsable) { return found.filter(\.isUsable) + found.filter { !$0.isUsable } }
        return found + [plainDockerfile(folder: folder, title: title, fileManager: fileManager)].compactMap { $0 }
    }

    private static func composeFile(
        folder: String, title: String, fileManager: FileManager, compose: any ComposeProjectReading
    ) async -> [ResolvedContainerDefinition] {
        let files = ComposeDefinitionResolver.files(in: folder, fileManager: fileManager)
        guard let first = files.first else { return [] }
        func unusable(_ issue: String, contents: [Data] = []) -> [ResolvedContainerDefinition] {
            [ComposeDefinitionResolver.unusable(
                issue, file: first, service: nil, contents: contents, folder: folder, title: "\(title) Compose"
            )]
        }
        // A link may lead out of the folder, to a file of this Mac's own.
        guard files.allSatisfy({ isInside($0, folder) }) else {
            return unusable("The Compose file is a link to a file outside this workspace folder.")
        }
        let contents = files.compactMap { read($0, fileManager: fileManager) }
        guard contents.count == files.count else { return unusable("ASTRA could not read the Compose file.") }
        guard !linksVariablesOutside(first, folder: folder, fileManager: fileManager) else {
            return unusable(outsideVariablesIssue, contents: contents)
        }
        switch await compose.project(files: files, folder: folder) {
        case .failure(let failure): return unusable(failure.issue, contents: contents)
        case .success(let project):
            return ComposeDefinitionResolver.definitions(
                project: project, files: files, contents: contents, folder: folder, title: title, fileManager: fileManager
            )
        }
    }

    private static let outsideVariablesIssue =
        "The .env file beside the Compose file is a link to a file outside this workspace folder, so ASTRA does not read the project."

    /// Compose fills `${NAME}` from a `.env` beside its first file, and what
    /// it fills in becomes a variable in a container. A link there may lead
    /// to a file of this Mac's own.
    private static func linksVariablesOutside(_ composeFile: String, folder: String, fileManager: FileManager) -> Bool {
        let path = ((composeFile as NSString).deletingLastPathComponent as NSString).appendingPathComponent(".env")
        return fileManager.fileExists(atPath: path) && !isInside(path, folder)
    }

    /// The features go into the image of a definition that names one or builds
    /// one itself. A Compose service's image is the Compose file's to name.
    private static func composeLeftOut(_ file: DevContainerFile) -> [ExecutionEnvironmentLeftOutItem] {
        file.leftOut + [file.features].compactMap { $0 }.map {
            .init(
                item: "Features \($0.summary)",
                reason: "ASTRA does not install features into a Compose service's image, so the tools these features add are missing. "
                    + "Install them in the service's Dockerfile."
            )
        }
    }

    /// `nil` when the file is not one that names a Compose service; the plain
    /// reading then says what it is, or what is wrong with it.
    private static func composeDevContainer(
        at path: String, folder: String, title: String, isOnlyOne: Bool,
        fileManager: FileManager, hostEnvironment: [String: String], compose: any ComposeProjectReading
    ) async -> ResolvedContainerDefinition? {
        guard let data = read(path, fileManager: fileManager), let text = String(data: data, encoding: .utf8),
              let file = try? DevContainerFile(
                  text: text, workspaceFolder: folder, definitionPath: path, hostEnvironment: hostEnvironment
              ), case .compose = file.source else { return nil }
        let displayName = isOnlyOne ? "\(title) Dev Container" : "\(title) \(file.name ?? folderName(of: path))"
        var contents = [data]
        func stop(_ issue: String, leftOut: [ExecutionEnvironmentLeftOutItem] = []) -> ResolvedContainerDefinition {
            let fingerprint = ContainerDefinitionFingerprint.content(contents)
            return ResolvedContainerDefinition(
                environment: WorkspaceExecutionEnvironment(
                    id: identifier("devcontainer", path: path, fingerprint: fingerprint),
                    kind: .devcontainer, displayName: displayName, sourcePath: folder,
                    configFingerprint: fingerprint, leftOutItems: composeLeftOut(file) + leftOut
                ),
                issue: issue
            )
        }
        if let reason = file.blockedReason { return stop(reason) }
        guard let serviceName = file.composeService, !file.composeFiles.isEmpty else {
            return stop("The dev container file names a Compose file and no service to work in.")
        }
        let base = (path as NSString).deletingLastPathComponent
        let files = file.composeFiles.map { followingLinks(resolve($0, from: base)) }
        guard files.allSatisfy({ isInside($0, folder) }) else {
            return stop("The dev container file names a Compose file outside this workspace folder. Add the folder that holds it as the workspace folder.")
        }
        for (written, composeFile) in zip(file.composeFiles, files) {
            guard let read = read(composeFile, fileManager: fileManager) else {
                return stop("The dev container file names a Compose file that is not there: \(written).")
            }
            contents.append(read)
        }
        guard !linksVariablesOutside(files[0], folder: folder, fileManager: fileManager) else { return stop(outsideVariablesIssue) }
        let project: ComposeProject
        switch await compose.project(files: files, folder: folder) {
        case .failure(let failure): return stop(failure.issue)
        case .success(let read): project = read
        }
        let service: ComposeDefinitionResolver.Service
        switch ComposeDefinitionResolver.read(
            serviceName, in: project, folder: folder, alsoStarting: file.composeRunServices, fileManager: fileManager
        ) {
        case .failure(let refusal): return stop(refusal.issue, leftOut: refusal.leftOut)
        case .success(let read): service = read
        }
        // The service says where it mounts the folder and which variables
        // its container has, so the file is read again with both: that is
        // what `${containerWorkspaceFolder}` and `${containerEnv:NAME}` mean.
        // The definition's own path is where an editor opens, which can be a
        // folder inside the checkout.
        let definition = (try? DevContainerFile(
            text: text, workspaceFolder: folder, definitionPath: path, hostEnvironment: hostEnvironment,
            checkoutPath: service.workspacePath, serviceVariables: service.variables
        )) ?? file
        guard let written = service.workspacePath ?? definition.workspacePath,
              let workspacePath = ContainerWorkspacePath.normalized(written) else {
            return stop("The dev container file puts the workspace at \(definition.workspacePath ?? "an unknown path"), where ASTRA cannot mount it.")
        }
        var environment = ComposeDefinitionResolver.environment(
            kind: .devcontainer, displayName: displayName, folder: folder, service: service, serviceName: serviceName,
            files: [path] + files, contents: contents, composeFile: files[0], workspacePath: workspacePath,
            user: definition.user, variables: definition.variables,
            volumes: definition.volumes.filter { $0.containerPath != workspacePath },
            setupCommands: definition.setupCommands, leftOut: composeLeftOut(definition)
        )
        environment.id = identifier("devcontainer", path: path, fingerprint: resolvedFingerprint(environment))
        return ResolvedContainerDefinition(environment: environment, issue: nil)
    }
}
