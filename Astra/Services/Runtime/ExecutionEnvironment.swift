import Foundation
import ASTRACore
import ASTRAModels
import ASTRAPersistence
import WorkspaceToolSupport

// Value types shared with Astra/Models/AgentTask.swift and
// Astra/Models/TaskRun.swift (WorkspaceExecutionEnvironment,
// ExecutionEnvironmentStore, ExecutionEnvironmentPathMapper, etc.) moved to
// ASTRACore/WorkspaceExecutionEnvironment.swift as part of Track A2 (breaking
// the Models↔Runtime cycle — see
// docs/architecture/swiftpm-target-extraction-models-persistence.md, Finding 2).
// Everything below is genuinely Runtime-specific (Docker discovery/planning
// against the live filesystem and AgentRuntimeProcessLaunchPlan) and stays here.

struct DockerWorkspaceCandidate: Identifiable, Equatable, Sendable {
    var id: String { environment.id }
    var environment: WorkspaceExecutionEnvironment
    var isRunnable: Bool
    var issue: String?
    /// Docker lists the image and it still cannot be used, so `issue` is what
    /// Docker answered and not that the image has to be built or downloaded.
    var didFailImageCheck = false

    mutating func failImageCheck(_ reason: String) {
        isRunnable = false
        didFailImageCheck = true
        issue = reason
    }
}

enum DockerWorkspaceDiscoveryService {
    static func candidates(
        primaryPath: String,
        additionalPaths: [String],
        fileManager: FileManager = .default
    ) -> [DockerWorkspaceCandidate] {
        var results: [DockerWorkspaceCandidate] = []
        for descriptor in WorkspacePathPresentation.descriptors(primaryPath: primaryPath, additionalPaths: additionalPaths) {
            let root = descriptor.path
            guard directoryExists(root, fileManager: fileManager) else { continue }
            results += ContainerDefinitionResolver.definitions(
                folder: root, title: descriptor.title, fileManager: fileManager
            ).map {
                DockerWorkspaceCandidate(
                    environment: $0.environment,
                    isRunnable: false,
                    issue: $0.issue ?? "Its image is not on this Mac yet."
                )
            }

            let compose = firstExisting(
                ["docker-compose.yml", "docker-compose.yaml", "compose.yml", "compose.yaml"].map {
                    (root as NSString).appendingPathComponent($0)
                },
                fileManager: fileManager
            )
            if let compose {
                results.append(DockerWorkspaceCandidate(
                    environment: WorkspaceExecutionEnvironment(
                        id: "compose:\(compose)",
                        kind: .dockerCompose,
                        displayName: "\(descriptor.title) Compose",
                        sourcePath: root,
                        composeFilePath: compose,
                        configFingerprint: fileFingerprint(at: compose, fileManager: fileManager)
                    ),
                    isRunnable: false,
                    issue: "Compose discovery is inert until ASTRA validates service volumes, network, and hooks."
                ))
            }
        }
        return results
    }

    /// The same with the project's Compose files read, which takes Docker's
    /// Compose plugin. A folder's definitions come in the order of their
    /// sources, so a Compose file is listed where it can be used.
    static func candidates(
        primaryPath: String,
        additionalPaths: [String],
        fileManager: FileManager = .default,
        compose: any ComposeProjectReading
    ) async -> [DockerWorkspaceCandidate] {
        var results: [DockerWorkspaceCandidate] = []
        for descriptor in WorkspacePathPresentation.descriptors(primaryPath: primaryPath, additionalPaths: additionalPaths) {
            guard directoryExists(descriptor.path, fileManager: fileManager) else { continue }
            results += await ContainerDefinitionResolver.definitions(
                folder: descriptor.path, title: descriptor.title, fileManager: fileManager, compose: compose
            ).map {
                DockerWorkspaceCandidate(
                    environment: $0.environment,
                    isRunnable: false,
                    issue: $0.issue ?? "Its image is not on this Mac yet."
                )
            }
        }
        return results
    }

    private static func directoryExists(_ path: String, fileManager: FileManager) -> Bool {
        var isDirectory = ObjCBool(false)
        return fileManager.fileExists(atPath: path, isDirectory: &isDirectory) && isDirectory.boolValue
    }

    private static func firstExisting(_ paths: [String], fileManager: FileManager) -> String? {
        paths.first { fileManager.fileExists(atPath: $0) }
    }

    static func generatedImageName(for root: String) -> String {
        let base = URL(fileURLWithPath: root).lastPathComponent
            .lowercased()
            .map { character -> Character in
                character.isLetter || character.isNumber || character == "-" || character == "_" ? character : "-"
            }
        let name = String(base).trimmingCharacters(in: CharacterSet(charactersIn: "-_"))
        return "astra-\(name.isEmpty ? "workspace" : name)"
    }

    private static func fileFingerprint(at path: String, fileManager: FileManager) -> String? {
        fileManager.contents(atPath: path).map { ContainerDefinitionFingerprint.content([$0]) }
    }
}

struct DockerRuntimeReadiness: Equatable, Sendable {
    enum State: String, Equatable, Sendable {
        case ready
        case unavailable
        case unsafeRemoteContext = "unsafe_remote_context"
        case composeUnavailable = "compose_unavailable"
    }

    var state: State
    var dockerPath: String?
    var version: String?
    var contextName: String?
    var issue: String?
}

enum DockerReadinessService {
    static func evaluate(
        dockerStatus: HealthStatus,
        dockerContext: String?,
        dockerHost: String?,
        dockerEndpoint: String? = nil,
        composeVersion: String? = nil,
        requiresCompose: Bool = false,
        allowRemoteContext: Bool = false
    ) -> DockerRuntimeReadiness {
        guard case let .healthy(path, version) = dockerStatus else {
            return DockerRuntimeReadiness(
                state: .unavailable,
                dockerPath: nil,
                version: nil,
                contextName: clean(dockerContext),
                issue: "Docker CLI or daemon is unavailable."
            )
        }

        let host = clean(dockerHost)
        let context = clean(dockerContext)
        if !allowRemoteContext,
           isRemoteContext(context: context, dockerHost: host, endpoint: clean(dockerEndpoint)) {
            return DockerRuntimeReadiness(
                state: .unsafeRemoteContext,
                dockerPath: path,
                version: version,
                contextName: context,
                issue: "ASTRA runs containers only on a Docker that lives on this Mac. The current Docker connection points to another machine."
            )
        }

        if requiresCompose,
           clean(composeVersion) == nil {
            return DockerRuntimeReadiness(
                state: .composeUnavailable,
                dockerPath: path,
                version: version,
                contextName: context,
                issue: "Docker Compose support was not detected."
            )
        }

        return DockerRuntimeReadiness(
            state: .ready,
            dockerPath: path,
            version: version,
            contextName: context,
            issue: nil
        )
    }

    /// The endpoint decides: a socket on this Mac is local whatever its
    /// context is called. The two names Docker itself gives a local daemon
    /// are trusted only when the CLI reported no endpoint at all.
    private static func isRemoteContext(context: String?, dockerHost: String?, endpoint: String?) -> Bool {
        if let host = dockerHost, !host.isEmpty, !DockerContextProbe.isLocalEndpoint(host) {
            return true
        }
        if let endpoint {
            return !DockerContextProbe.isLocalEndpoint(endpoint)
        }
        if let context = context?.lowercased(),
           !context.isEmpty,
           context != "default",
           context != "desktop-linux" {
            return true
        }
        return false
    }

    private static func clean(_ value: String?) -> String? {
        let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }
}

enum DockerExecutionPlanningError: LocalizedError, Equatable {
    case unsupportedEnvironment(String)
    case missingImage(String)
    case unusableWorkspacePath(String)
    case missingRuntimeExecutable
    case worktreeUnavailable(String)
    case invalidWorktreeBinding
    case forbiddenMount(String)
    case privilegedDenied
    case hostNetworkDenied
    case dockerSocketDenied
    case invalidImageReference(String)

    var errorDescription: String? {
        switch self {
        case .unsupportedEnvironment(let kind):
            return "Execution environment \(kind) is discovered but not runnable yet."
        case .missingImage(let id):
            return "Docker environment \(id) has no image configured."
        case .unusableWorkspacePath(let path):
            return "The project's container definition puts the workspace at \(path), where ASTRA cannot mount it."
        case .missingRuntimeExecutable:
            return "Docker environment must declare the provider executable path inside the image."
        case .worktreeUnavailable(let path):
            return "The task worktree is missing at \(path). Restore it or select another checkout before running."
        case .invalidWorktreeBinding:
            return "The task's worktree binding is unreadable; restore it before running Docker commands."
        case .forbiddenMount(let path):
            return "Docker environment tried to mount a forbidden host path: \(path)."
        case .privilegedDenied:
            return "Privileged Docker containers are not allowed for ASTRA task execution."
        case .hostNetworkDenied:
            return "Docker host networking is not allowed for ASTRA task execution."
        case .dockerSocketDenied:
            return "Mounting the Docker socket into task containers is not allowed."
        case .invalidImageReference(let image):
            return "Docker image reference is not safe to pass to docker run: \(image)."
        }
    }
}

enum DockerExecutionPlanner {
    static let defaultDockerExecutable = "/usr/bin/env"

    struct EnvironmentSnapshot: Equatable, Sendable {
        let taskSnapshotJSON: String?
        let workspaceEnvironmentJSON: String?
        let isDraft: Bool
        let hasRuns: Bool
    }

    static func resolveEnvironment(for task: AgentTask) -> WorkspaceExecutionEnvironment {
        if let snapshot = task.executionEnvironmentSnapshotJSON,
           !snapshot.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return ExecutionEnvironmentStore.decode(snapshot)
        }
        if task.status != .draft || !task.runs.isEmpty { return .host }
        return resolveEnvironment(from: EnvironmentSnapshot(
            taskSnapshotJSON: nil,
            workspaceEnvironmentJSON: task.workspace?.activeExecutionEnvironmentJSON,
            isDraft: true,
            hasRuns: false
        ))
    }

    static func resolveEnvironment(from snapshot: EnvironmentSnapshot) -> WorkspaceExecutionEnvironment {
        if let snapshot = snapshot.taskSnapshotJSON,
           !snapshot.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return ExecutionEnvironmentStore.decode(snapshot)
        }
        if !snapshot.isDraft || snapshot.hasRuns {
            return .host
        }
        if let workspaceEnvironmentJSON = snapshot.workspaceEnvironmentJSON {
            return ExecutionEnvironmentStore.decode(workspaceEnvironmentJSON)
        }
        return .host
    }

    /// Why ASTRA will not run anything in this container with these folders.
    static func refusal(
        of environment: WorkspaceExecutionEnvironment, mounts: [ExecutionEnvironmentMount]
    ) -> DockerExecutionPlanningError? {
        guard environment.kind == .dockerImage || environment.isProjectDefinition else {
            return .unsupportedEnvironment(environment.kind.rawValue)
        }
        // The path comes from a project file, and the saved copy may have come
        // from an imported workspace, so it is checked again here.
        if environment.isProjectDefinition,
           ContainerWorkspacePath.normalized(environment.containerWorkingDirectory) == nil {
            return .unusableWorkspacePath(environment.containerWorkingDirectory)
        }
        guard !environment.privileged else { return .privilegedDenied }
        guard environment.networkMode != "host" else { return .hostNetworkDenied }
        guard let image = environment.image, !image.isEmpty else { return .missingImage(environment.id) }
        guard isSafeDockerImageReference(image) else { return .invalidImageReference(image) }
        for mount in mounts {
            let canonical = ExecutionSandbox.canonicalize(mount.hostPath) ?? mount.hostPath
            if isDockerSocketMount(rawPath: mount.hostPath, canonicalPath: canonical) { return .dockerSocketDenied }
            // Read-only too: the helpers on the provider's `PATH` are the Mac's.
            if ExecutionSandbox.isForbiddenWritableRoot(canonical) || ExecutionSandbox.isOverlyBroadRoot(canonical)
                || TaskRuntimeHelperDirectory.isReached(byMountOf: mount.hostPath) {
                return .forbiddenMount(mount.hostPath)
            }
        }
        return nil
    }

    static func plan(
        base: AgentRuntimeProcessLaunchPlan,
        environment: WorkspaceExecutionEnvironment,
        task: AgentTask,
        runID: UUID?,
        workspaceAccess: TaskExecutionResourceAccess = .exclusive,
        additionalReadOnlyInputPaths: [String] = [],
        dockerRuntime: DockerRuntimeResolution = .environmentLookup
    ) -> Result<AgentRuntimeProcessLaunchPlan, DockerExecutionPlanningError> {
        guard environment.isContainerized else { return .success(base) }
        if TaskWorktreeBinding.eventForInheritance(from: task) != nil {
            var isDirectory = ObjCBool(false)
            guard FileManager.default.fileExists(atPath: base.currentDirectory, isDirectory: &isDirectory),
                  isDirectory.boolValue else {
                return .failure(.worktreeUnavailable(base.currentDirectory))
            }
        }
        switch TaskWorktreeBinding.state(of: task) {
        case .none, .bound, .retargeted:
            break
        case .invalid:
            return .failure(.invalidWorktreeBinding)
        }
        let mounts = mountPlan(
            base: base,
            environment: environment,
            task: task,
            workspaceAccess: workspaceAccess,
            additionalReadOnlyInputPaths: additionalReadOnlyInputPaths
        )
        if let refusal = refusal(of: environment, mounts: mounts) { return .failure(refusal) }
        guard let image = environment.image else { return .failure(.missingImage(environment.id)) }

        let mapper = ExecutionEnvironmentPathMapper(mounts: mounts)
        let containerCurrentDirectory = mapper.containerPath(forHostPath: base.currentDirectory)
            ?? environment.containerWorkingDirectory
        let name = "astra-\(task.id.uuidString.prefix(8).lowercased())-\((runID?.uuidString.prefix(8).lowercased()) ?? "run")"
        var resolvedEnvironment = environment
        resolvedEnvironment.mounts = mounts

        guard environment.providerRunsInsideContainer else {
            return .success(hostProviderWorkspaceContainerPlan(
                base: base,
                environment: resolvedEnvironment,
                image: image,
                containerName: DockerWorkspaceMCPProjection.containerName(taskID: task.id),
                containerCurrentDirectory: containerCurrentDirectory,
                mounts: mounts,
                mapper: mapper
            ))
        }

        let explicitExecutable = environment.runtimeExecutablePath?.trimmingCharacters(in: .whitespacesAndNewlines)
        let providerExecutable = URL(fileURLWithPath: base.executablePath).lastPathComponent
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let containerExecutable = explicitExecutable?.isEmpty == false ? explicitExecutable! : providerExecutable
        guard !containerExecutable.isEmpty else { return .failure(.missingRuntimeExecutable) }
        var dockerArgs = dockerRuntime.usesEnvironmentLookup ? ["docker"] : []
        dockerArgs += [
            "run", "--rm", "-i",
            "--name", name,
            "--label", "com.coral.astra.task=\(task.id.uuidString)",
            "--label", "com.coral.astra.environment=\(environment.id)",
            "--workdir", containerCurrentDirectory,
            "--network", environment.networkMode
        ]
        if let user = environment.user, !user.isEmpty {
            dockerArgs += ["--user", user]
        }
        for mount in mounts {
            dockerArgs += ["--volume", "\(mount.hostPath):\(mount.containerPath):\(mount.access.rawValue)"]
        }

        let allowedEnv = containerEnvironment(baseEnvironment: base.environment, environment: environment)
        for key in allowedEnv.keys.sorted() {
            // The container PATH belongs in the docker argument, while the host
            // Docker process must retain its CLI directory for credential helpers.
            if key == "PATH", let path = allowedEnv[key] {
                dockerArgs += ["--env", "PATH=\(path)"]
            } else {
                dockerArgs += ["--env", key]
            }
        }
        let unset = DockerWorkspaceContainerStart.removableVariables(environment.unsetContainerVariables ?? []).filter { allowedEnv[$0] == nil }
        for key in unset { dockerArgs += ["--env", key] }
        dockerArgs.append("--")
        dockerArgs.append(image)
        let providerCommandIndex = dockerArgs.count
        dockerArgs.append(containerExecutable)
        dockerArgs.append(contentsOf: base.arguments)

        var commandFields = base.commandPlannedFields
        commandFields["execution_environment_kind"] = environment.kind.rawValue
        commandFields["execution_environment_id"] = environment.id
        commandFields["execution_environment_fingerprint"] = environment.signatureFingerprint
        commandFields["execution_environment_provider_placement"] = environment.effectiveProviderPlacement.rawValue
        commandFields["workspace_executor"] = "docker"
        commandFields["workspace_executor_mode"] = "provider_inside_container"
        commandFields["workspace_command_placement"] = environment.workspaceCommandPlacement
        commandFields["shell_route"] = environment.workspaceShellRoute
        commandFields["container_image"] = image
        commandFields["container_image_digest"] = environment.imageDigest ?? ""
        commandFields["container_name"] = name
        commandFields["container_workdir"] = containerCurrentDirectory
        commandFields["container_executable"] = containerExecutable
        commandFields["container_mount_count"] = String(mounts.count)
        commandFields["container_mount_summary"] = mountSummary(mounts)
        commandFields["container_network_mode"] = environment.networkMode
        commandFields["container_privileged"] = String(environment.privileged)
        commandFields["container_env_key_count"] = String(allowedEnv.count)
        commandFields["container_credential_projection_count"] = String(environment.effectiveCredentialProjections.count)
        commandFields["container_credential_projection_summary"] = credentialProjectionSummary(environment)
        commandFields["container_executable_source"] = explicitExecutable == nil ? "provider_basename" : "environment"
        commandFields["docker_argument_count"] = String(dockerArgs.count)
        commandFields["os_sandbox_claim"] = "false"

        var processEnvironment = dockerRuntime.environment
        for key in unset { processEnvironment.removeValue(forKey: key) }
        for (key, value) in allowedEnv where key != "PATH" {
            processEnvironment[key] = value
        }

        var resolvedPlan = AgentRuntimeProcessLaunchPlan(
            runtime: base.runtime,
            executablePath: dockerRuntime.executablePath,
            arguments: dockerArgs,
            currentDirectory: base.currentDirectory,
            environment: processEnvironment,
            browserShimDirectory: base.browserShimDirectory,
            providerVersion: base.providerVersion,
            parsesJSONLines: base.parsesJSONLines,
            directoriesToCreate: base.directoriesToCreate,
            sandboxReadablePaths: [],
            sandboxHomeStateAccess: base.sandboxHomeStateAccess,
            sandboxProtectedWriteDenyPaths: [],
            providerDetectedFields: base.providerDetectedFields,
            commandPlannedFields: commandFields,
            interactiveAsk: base.interactiveAsk,
            pathMapper: mapper,
            executionEnvironment: resolvedEnvironment,
            sharedConfigurationHostURL: base.sharedConfigurationURLOnHost
        )
        resolvedPlan.containerProviderCommandIndex = providerCommandIndex
        return .success(resolvedPlan)
    }

    private static func hostProviderWorkspaceContainerPlan(
        base: AgentRuntimeProcessLaunchPlan,
        environment: WorkspaceExecutionEnvironment,
        image: String,
        containerName: String,
        containerCurrentDirectory: String,
        mounts: [ExecutionEnvironmentMount],
        mapper: ExecutionEnvironmentPathMapper
    ) -> AgentRuntimeProcessLaunchPlan {
        let containerEnv = credentialProjectionEnvironment(environment: environment)
        var processEnvironment = base.environment
        if processEnvironment["ASTRA_WORKSPACE_DOCKER_MOUNTS"] != nil {
            processEnvironment["ASTRA_WORKSPACE_DOCKER_MOUNTS"] = DockerWorkspaceMCPProjection.mountsJSON(mounts)
        }
        var commandFields = base.commandPlannedFields
        commandFields["execution_environment_kind"] = environment.kind.rawValue
        commandFields["execution_environment_id"] = environment.id
        commandFields["execution_environment_fingerprint"] = environment.signatureFingerprint
        commandFields["execution_environment_provider_placement"] = environment.effectiveProviderPlacement.rawValue
        commandFields["workspace_executor"] = "docker"
        commandFields["workspace_executor_mode"] = "host_provider_container_workspace"
        commandFields["workspace_command_placement"] = environment.workspaceCommandPlacement
        commandFields["shell_route"] = environment.shellRouteRecord(
            for: AgentRuntimeCapabilityProfileService.profile(for: base.runtime, executablePath: base.executablePath)
        )
        commandFields["container_image"] = image
        commandFields["container_image_digest"] = environment.imageDigest ?? ""
        commandFields["container_name"] = containerName
        commandFields["container_workdir"] = containerCurrentDirectory
        commandFields["container_mount_count"] = String(mounts.count)
        commandFields["container_mount_summary"] = mountSummary(mounts)
        commandFields["container_network_mode"] = environment.networkMode
        commandFields["container_privileged"] = String(environment.privileged)
        commandFields["container_env_key_count"] = String(containerEnv.count)
        commandFields["container_credential_projection_count"] = String(environment.effectiveCredentialProjections.count)
        commandFields["container_credential_projection_summary"] = credentialProjectionSummary(environment)
        commandFields["container_executable_source"] = commandFields["shell_route"]
        commandFields["os_sandbox_claim"] = "true"

        return AgentRuntimeProcessLaunchPlan(
            runtime: base.runtime,
            executablePath: base.executablePath,
            arguments: base.arguments,
            currentDirectory: base.currentDirectory,
            environment: processEnvironment,
            browserShimDirectory: base.browserShimDirectory,
            providerVersion: base.providerVersion,
            parsesJSONLines: base.parsesJSONLines,
            directoriesToCreate: base.directoriesToCreate,
            // A relay run calls ASTRA's helper from its own shell, inside its sandbox.
            sandboxReadablePaths: base.sandboxReadablePaths + (commandFields["shell_route"] == DockerWorkspaceShellRoute.commandLineRecord
                ? [RuntimePathResolver.astraToolsPath] : []),
            sandboxHomeStateAccess: base.sandboxHomeStateAccess,
            sandboxProtectedWriteDenyPaths: base.sandboxProtectedWriteDenyPaths,
            providerDetectedFields: base.providerDetectedFields,
            commandPlannedFields: commandFields,
            interactiveAsk: base.interactiveAsk,
            pathMapper: mapper,
            executionEnvironment: environment,
            sharedConfigurationHostURL: base.sharedConfigurationHostURL
        )
    }

    static func isDockerSocketMount(rawPath: String, canonicalPath: String? = nil) -> Bool {
        let raw = WorkspacePathPresentation.standardizedPath(rawPath)
        let canonical = canonicalPath ?? ExecutionSandbox.canonicalize(rawPath) ?? raw
        // Every local runtime puts its socket in a folder of its own
        // (`~/.colima/…`, `~/.orbstack/run`, `~/.rd`, Podman's machine folder),
        // so the file's name decides, not a list of folders. A daemon can
        // listen at any other name too, so no socket is mounted at all.
        var info = stat()
        if stat(canonical, &info) == 0, info.st_mode & S_IFMT == S_IFSOCK { return true }
        return [raw, canonical].contains { path in
            let name = (path as NSString).lastPathComponent.lowercased()
            return name.hasSuffix("docker.sock")
                || (name.hasPrefix("podman") && name.hasSuffix(".sock"))
        }
    }

    static func isSafeDockerImageReference(_ image: String) -> Bool {
        let trimmed = image.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed == image,
              !trimmed.isEmpty,
              !trimmed.hasPrefix("-"),
              trimmed.rangeOfCharacter(from: .whitespacesAndNewlines) == nil else {
            return false
        }
        guard trimmed.range(of: #"^[A-Za-z0-9][A-Za-z0-9._:/@+-]*$"#, options: .regularExpression) != nil else {
            return false
        }
        guard !trimmed.contains("://"),
              !trimmed.contains(".."),
              !trimmed.contains("//"),
              !trimmed.hasSuffix(":"),
              !trimmed.hasSuffix("/") else {
            return false
        }
        return true
    }

    static func mountPlan(
        base: AgentRuntimeProcessLaunchPlan,
        environment: WorkspaceExecutionEnvironment,
        task: AgentTask,
        workspaceAccess: TaskExecutionResourceAccess = .exclusive,
        additionalReadOnlyInputPaths: [String] = []
    ) -> [ExecutionEnvironmentMount] {
        mountPlan(
            currentDirectory: base.currentDirectory,
            environment: environment,
            task: task,
            workspaceAccess: workspaceAccess,
            additionalReadOnlyInputPaths: additionalReadOnlyInputPaths
        )
    }

    static func mountPlan(
        currentDirectory: String,
        environment: WorkspaceExecutionEnvironment,
        task: AgentTask,
        workspaceAccess: TaskExecutionResourceAccess = .exclusive,
        additionalReadOnlyInputPaths: [String] = [],
        homeDirectoryPath: String = FileManager.default.homeDirectoryForCurrentUser.path
    ) -> [ExecutionEnvironmentMount] {
        var mounts = environment.mounts
        let taskAccess = TaskWorkspaceAccess(task: task)
        // A worktree's submodules find their Git directories, and those
        // find them back, by relative paths that hold only at the host's own
        // layout, so such a checkout is mounted where it lives, beside its
        // natively mounted Git metadata; the working directory follows it.
        let keepsHostLayout = taskAccess.runsInPreparedCheckout && taskAccess.runtimeWorktreeHasSubmoduleRepositories
        let definitionLayout = ContainerDefinitionMountLayout.resolve(
            environment: environment, currentDirectory: currentDirectory, taskAccess: taskAccess
        )
        let declaredCheckoutPath = definitionLayout?.checkoutContainerPath ?? environment.containerWorkingDirectory
        let checkoutContainerPath: String
        if keepsHostLayout {
            checkoutContainerPath = WorkspacePathPresentation.standardizedPath(currentDirectory)
        } else if taskAccess.gitMetadataOccupies(containerPath: declaredCheckoutPath) {
            checkoutContainerPath = ContainerDefinitionMountLayout.separateCheckoutPath
        } else {
            checkoutContainerPath = declaredCheckoutPath
        }
        // A bound worktree and a draft retargeted to another verified
        // checkout both mount that checkout at `checkoutContainerPath`, and
        // both keep their source checkouts read-only.
        if taskAccess.runsInPreparedCheckout {
            let sources = taskAccess.protectedSourceCheckouts.map {
                ExecutionSandbox.canonicalize($0) ?? WorkspacePathPresentation.standardizedPath($0)
            }
            let checkout = ExecutionSandbox.canonicalize(currentDirectory)
                ?? WorkspacePathPresentation.standardizedPath(currentDirectory)
            // The shared Git directory is protected the same way, even where
            // it lies outside the source checkout, as a linked checkout's
            // does: a saved alias of it would reach the source's index. What
            // Git in this checkout writes there is mounted writable below.
            // Sibling worktrees of the same repository too: the run holds no
            // claim on them, so a saved mount of one, or of a folder holding
            // them such as the worktrees root, is read-only.
            // The primary checkout is no registered sibling: it is found from
            // the shared Git directory. Where that doesn't name it, or a
            // registry entry can't be read, every saved mount is kept
            // read-only, since any may reach a checkout left out.
            var siblingPaths: [String] = []
            var checkoutsUnknown = false
            for metadata in taskAccess.runtimeWorktreeGitMetadataPaths {
                guard let registered = TaskWorktreeBinding.registeredCheckouts(commonDirectory: metadata) else {
                    checkoutsUnknown = true
                    continue
                }
                siblingPaths += registered
            }
            if let common = taskAccess.runtimeWorktreeGitMetadataPaths.first {
                switch TaskWorktreeBinding.primaryCheckout(
                    commonDirectory: common, candidates: taskAccess.protectedSourceCheckouts + mounts.map(\.hostPath)
                ) {
                case .known(let primary): siblingPaths.append(primary)
                case .bare: break
                case .unknown: checkoutsUnknown = true
                }
            }
            let siblings = siblingPaths
                .map { ExecutionSandbox.canonicalize($0) ?? WorkspacePathPresentation.standardizedPath($0) }
            let protected = sources + (taskAccess.runtimeWorktreeGitMetadataPaths + siblings).map {
                ExecutionSandbox.canonicalize($0) ?? WorkspacePathPresentation.standardizedPath($0)
            }.filter { $0 != checkout }
            let writableNestedRepositories = Set(taskAccess.runtimeWritablePaths.map {
                ExecutionSandbox.canonicalize($0) ?? WorkspacePathPresentation.standardizedPath($0)
            })
            // The worktree is mounted at `checkoutContainerPath` below, so an
            // unrelated saved mount there moves aside rather than giving Docker
            // two mounts at one path; it keeps its access and stays mapped.
            var relocatedWorkdir = "/mnt/astra/workspace-primary"
            var suffix = 1
            while mounts.contains(where: { $0.containerPath == relocatedWorkdir }) {
                suffix += 1
                relocatedWorkdir = "/mnt/astra/workspace-primary-\(suffix)"
            }
            // A saved role is only a label from durable JSON: the exemption
            // holds for the task's own folder and a credential this
            // environment still projects, never for whatever claims the role.
            let taskFolder = ExecutionSandbox.canonicalize(taskAccess.taskFolder)
                ?? WorkspacePathPresentation.standardizedPath(taskAccess.taskFolder)
            let projectedCredentials = Set(environment.effectiveCredentialProjections.map {
                ExecutionSandbox.canonicalize($0.mount.hostPath) ?? WorkspacePathPresentation.standardizedPath($0.mount.hostPath)
            })
            mounts = mounts.compactMap { mount in
                let host = ExecutionSandbox.canonicalize(mount.hostPath)
                    ?? WorkspacePathPresentation.standardizedPath(mount.hostPath)
                if mount.role == .taskFolder, host == taskFolder { return mount }
                if mount.role == .credential, projectedCredentials.contains(host) { return mount }
                // A saved mount of the checkout itself, as a draft retargeted
                // back to its configured repository has, is dropped: the
                // checkout is mounted at the working directory below, and a
                // relocated copy would take its host path's only slot.
                if host == checkout { return nil }
                let touchesSource = protected.contains { source in
                    host == source || source.hasPrefix(host + "/") || host.hasPrefix(source + "/")
                }
                guard touchesSource else {
                    // Where a checkout is unknown, it may be here.
                    let access = checkoutsUnknown ? .readOnly : mount.access
                    guard mount.containerPath == checkoutContainerPath else {
                        return ExecutionEnvironmentMount(
                            hostPath: mount.hostPath, containerPath: mount.containerPath, access: access, role: mount.role
                        )
                    }
                    return ExecutionEnvironmentMount(
                        hostPath: mount.hostPath, containerPath: relocatedWorkdir, access: access, role: mount.role
                    )
                }
                if sources.contains(where: { host.hasPrefix($0 + "/") }), writableNestedRepositories.contains(host) {
                    return mount
                }
                // A saved workspace mount cannot compete with the worktree
                // for the container's working directory or restore source writes.
                if mount.containerPath == checkoutContainerPath { return nil }
                return ExecutionEnvironmentMount(
                    hostPath: mount.hostPath,
                    containerPath: mount.containerPath,
                    access: .readOnly,
                    role: mount.role
                )
            }
        }
        if workspaceAccess == .shared {
            // Environment snapshots are durable and may have been produced by
            // an earlier exclusive run.  Do not let a stale rw mount survive
            // merely because appendMount deduplicates by host path: a shared
            // request must downgrade every inherited workspace mount before
            // the new plan is assembled.  The per-task output folder remains
            // the only writable exception.
            let taskFolder = ExecutionSandbox.canonicalize(TaskWorkspaceAccess(task: task).taskFolder)
            mounts = mounts.map { mount in
                let canonicalHostPath = ExecutionSandbox.canonicalize(mount.hostPath) ?? mount.hostPath
                guard canonicalHostPath != taskFolder else { return mount }
                guard mount.role != .credential else { return mount }
                return ExecutionEnvironmentMount(
                    hostPath: mount.hostPath,
                    containerPath: mount.containerPath,
                    access: .readOnly,
                    role: mount.role
                )
            }
        }
        func appendMount(_ mount: ExecutionEnvironmentMount, avoidContainerCollision: Bool = false) {
            let standardized = WorkspacePathPresentation.standardizedPath(mount.hostPath)
            guard !standardized.isEmpty else { return }
            guard !mounts.contains(where: { $0.hostPath == standardized }) else { return }
            if avoidContainerCollision,
               mounts.contains(where: { $0.containerPath == mount.containerPath }) {
                return
            }
            mounts.append(mount)
        }
        func append(
            _ hostPath: String,
            _ containerPath: String,
            _ role: ExecutionEnvironmentMountRole,
            access: ExecutionEnvironmentMountAccess = .readWrite
        ) {
            let standardized = WorkspacePathPresentation.standardizedPath(hostPath)
            guard !standardized.isEmpty else { return }
            appendMount(ExecutionEnvironmentMount(
                hostPath: standardized,
                containerPath: containerPath,
                access: access,
                role: role
            ))
        }
        func unusedContainerPath(_ preferred: String) -> String {
            var path = preferred
            var suffix = 1
            while mounts.contains(where: { $0.containerPath == path }) {
                suffix += 1
                path = "\(preferred)-\(suffix)"
            }
            return path
        }
        func appendReadOnlyPath(_ rawHostPath: String, fallbackContainerPath: String) {
            let hostPath = WorkspacePathPresentation.standardizedPath(rawHostPath)
            guard !hostPath.isEmpty else { return }
            let canonicalHostPath = ExecutionSandbox.canonicalize(hostPath) ?? hostPath

            if let exactIndex = mounts.firstIndex(where: {
                let existingPath = WorkspacePathPresentation.standardizedPath($0.hostPath)
                let existingIdentity = ExecutionSandbox.canonicalize(existingPath) ?? existingPath
                return existingIdentity == canonicalHostPath
            }) {
                let existing = mounts[exactIndex]
                mounts[exactIndex] = ExecutionEnvironmentMount(
                    hostPath: hostPath,
                    containerPath: existing.containerPath,
                    access: .readOnly,
                    role: .additionalPath
                )
            }

            // If the path lives under a writable mount, overlay it read-only at
            // the same container path. Mounting it only at /mnt/astra/input-N
            // would leave the writable parent spelling as a bypass. Nested
            // workspace folders give a file several spellings, so each of them
            // is covered, the closest folder's first. A path that already has a
            // mount of its own hides the writable parent there.
            let spellings = mounts
                .compactMap { mount -> (depth: Int, containerPath: String)? in
                    let visibleRoot = WorkspacePathPresentation.standardizedPath(mount.hostPath)
                    let root = ExecutionSandbox.canonicalize(visibleRoot) ?? visibleRoot
                    guard mount.access == .readWrite, !root.isEmpty,
                          canonicalHostPath.hasPrefix(root + "/") else { return nil }
                    let suffix = String(canonicalHostPath.dropFirst(root.count + 1))
                    return (root.count, (mount.containerPath as NSString).appendingPathComponent(suffix))
                }
                .sorted { $0.depth > $1.depth }
                .map(\.containerPath)
            func overlay(at containerPath: String) {
                guard !mounts.contains(where: { $0.containerPath == containerPath }) else { return }
                mounts.append(ExecutionEnvironmentMount(
                    hostPath: hostPath, containerPath: containerPath, access: .readOnly, role: .additionalPath
                ))
            }
            spellings.forEach(overlay)
            if !mounts.contains(where: { $0.hostPath == hostPath }) {
                overlay(at: unusedContainerPath(fallbackContainerPath))
            }
        }

        append(
            currentDirectory,
            checkoutContainerPath,
            .workspace,
            access: workspaceAccess == .shared ? .readOnly : .readWrite
        )
        // The folder the project's definition describes takes the path the
        // definition names, also when the task's checkout is another folder.
        // Its access is final here: the read-only loop below overlays what it
        // finds under a writable folder, which could land on the checkout.
        if let layout = definitionLayout, let folder = layout.definitionFolder {
            append(
                folder, environment.containerWorkingDirectory, .additionalPath,
                access: workspaceAccess == .shared || layout.isDefinitionFolderReadOnly ? .readOnly : .readWrite
            )
        } else if keepsHostLayout, environment.isProjectDefinition,
                  !taskAccess.gitMetadataOccupies(containerPath: environment.containerWorkingDirectory),
                  !mounts.contains(where: { $0.containerPath == environment.containerWorkingDirectory }) {
            // The project's variables name this path, so the checkout is there
            // too. Read-only: what is protected inside the checkout is
            // protected at the host layout's path, and must not open here.
            mounts.append(ExecutionEnvironmentMount(
                hostPath: WorkspacePathPresentation.standardizedPath(currentDirectory),
                containerPath: environment.containerWorkingDirectory, access: .readOnly, role: .additionalPath
            ))
        }
        append(taskAccess.taskFolder, "/astra/task", .taskFolder)
        var index = 1
        for path in AgentRuntimeProcessRunner.runtimeWritablePaths(for: task, workspaceAccess: workspaceAccess) {
            let standardized = WorkspacePathPresentation.standardizedPath(path)
            guard standardized != WorkspacePathPresentation.standardizedPath(currentDirectory),
                  standardized != WorkspacePathPresentation.standardizedPath(taskAccess.taskFolder) else {
                continue
            }
            append(standardized, "/mnt/astra/path-\(index)", .additionalPath)
            index += 1
        }
        // Folders the run may read but not write, such as a source checkout
        // replaced by the task's worktree, stay visible read-only. A saved
        // writable mount of one of them is downgraded rather than kept.
        for (offset, path) in taskAccess.runtimeReadOnlyWorkspacePaths.enumerated() {
            let standardized = WorkspacePathPresentation.standardizedPath(path)
            guard standardized != WorkspacePathPresentation.standardizedPath(currentDirectory) else { continue }
            appendReadOnlyPath(standardized, fallbackContainerPath: "/mnt/astra/read-only-workspace-\(offset + 1)")
        }
        // The shared Git directory is mounted read-only, with what Git in this
        // checkout writes there mounted over it at the same paths.
        let writableMetadata = workspaceAccess == .shared ? [] : taskAccess.runtimeWorktreeGitWritableMetadataPaths
        for (metadata, access) in taskAccess.runtimeWorktreeGitMetadataPaths.map({ ($0, ExecutionEnvironmentMountAccess.readOnly) })
            + writableMetadata.map({ ($0, ExecutionEnvironmentMountAccess.readWrite) }) {
            let path = WorkspacePathPresentation.standardizedPath(metadata)
            // A saved mount of exactly this path takes the run's access, so
            // a saved writable copy never reopens the source checkout's index.
            if let index = mounts.firstIndex(where: { $0.hostPath == path && $0.containerPath == path }) {
                mounts[index] = ExecutionEnvironmentMount(
                    hostPath: path, containerPath: path, access: access, role: mounts[index].role
                )
                continue
            }
            // The .git file names this exact path, so a saved mount of
            // something else there moves aside rather than giving Docker two
            // mounts at one destination.
            if let index = mounts.firstIndex(where: { $0.containerPath == path }) {
                let other = mounts[index]
                mounts[index] = ExecutionEnvironmentMount(
                    hostPath: other.hostPath, containerPath: unusedContainerPath("/mnt/astra/relocated-mount"),
                    access: other.access, role: other.role
                )
            }
            // A linked worktree's .git file holds an absolute host path.
            // Mount only its verified common directory at that same path.
            mounts.append(ExecutionEnvironmentMount(hostPath: path, containerPath: path, access: access, role: .additionalPath))
        }
        var inputIndex = 1
        var seenInputs: Set<String> = []
        for path in taskAccess.runtimeReadOnlyInputPaths + additionalReadOnlyInputPaths {
            let standardized = WorkspacePathPresentation.standardizedPath(path)
            guard !standardized.isEmpty else { continue }
            let identity = ExecutionSandbox.canonicalize(standardized) ?? standardized
            guard seenInputs.insert(identity).inserted else { continue }
            appendReadOnlyPath(standardized, fallbackContainerPath: "/mnt/astra/input-\(inputIndex)")
            inputIndex += 1
        }
        for projection in environment.effectiveCredentialProjections {
            appendMount(projection.mount, avoidContainerCollision: true)
        }
        return ContainerCredentialLaunchGate.keepingDeclinedOut(
            mounts, environment: environment, taskID: task.id, currentDirectory: currentDirectory, homeDirectoryPath: homeDirectoryPath
        )
    }

    static func snapshotForRun(
        task: AgentTask,
        currentDirectory: String,
        workspaceAccess: TaskExecutionResourceAccess = .exclusive,
        additionalReadOnlyInputPaths: [String] = []
    ) -> WorkspaceExecutionEnvironment {
        var environment = resolveEnvironment(for: task)
        guard environment.isContainerized else { return environment }
        environment.mounts = mountPlan(
            currentDirectory: currentDirectory,
            environment: environment,
            task: task,
            workspaceAccess: workspaceAccess,
            additionalReadOnlyInputPaths: additionalReadOnlyInputPaths
        )
        return environment
    }

    private static func containerEnvironment(
        baseEnvironment: [String: String],
        environment: WorkspaceExecutionEnvironment
    ) -> [String: String] {
        let allowed = Set(environment.environmentKeyAllowlist)
        var result: [String: String] = allowed.isEmpty
            ? [:]
            : baseEnvironment.filter { allowed.contains($0.key) }
        for (key, value) in credentialProjectionEnvironment(environment: environment) {
            result[key] = value
        }
        return result
    }

    /// With `taskID`, leaves out a credential the person declined for that
    /// task, whatever the environment still carries. The container shell reads
    /// these variables to tell whether `gcloud` and `bq` are connected.
    static func credentialProjectionEnvironment(
        environment: WorkspaceExecutionEnvironment, taskID: UUID? = nil
    ) -> [String: String] {
        var result: [String: String] = [:]
        for projection in environment.effectiveCredentialProjections {
            if let taskID, environment.declines(projection.id, for: taskID) { continue }
            for (key, value) in projection.environment {
                result[key] = value
            }
        }
        return result
    }

    static func credentialProjectionSummary(_ environment: WorkspaceExecutionEnvironment) -> String {
        environment.effectiveCredentialProjections
            .map { "\($0.displayName):\($0.access.rawValue):\($0.containerPath)" }
            .sorted()
            .joined(separator: ",")
    }

    static func mountSummary(_ mounts: [ExecutionEnvironmentMount]) -> String {
        mounts
            .map { "\($0.role.rawValue):\($0.access.rawValue):\($0.hostPath)=\($0.containerPath)" }
            .sorted()
            .joined(separator: ",")
    }
}

struct DockerRuntimeFailureDiagnostic: Equatable, Sendable {
    var stopReason: String
    var message: String
    var auditFields: [String: String]
}

enum DockerRuntimeFailureDiagnostics {
    static func diagnose(
        exitCode: Int,
        error: String,
        plan: AgentRuntimeProcessLaunchPlan
    ) -> DockerRuntimeFailureDiagnostic? {
        guard plan.executionEnvironment.isContainerized else { return nil }
        let cleanedError = oneLine(error)
        guard !cleanedError.isEmpty else { return nil }

        let lower = cleanedError.lowercased()
        guard looksLikeDockerLaunchFailure(lower) else { return nil }

        let environment = plan.executionEnvironment
        let image = clean(plan.commandPlannedFields["container_image"]) ?? environment.image ?? "selected image"
        let executable = clean(plan.commandPlannedFields["container_executable"])
            ?? clean(environment.runtimeExecutablePath)
            ?? URL(fileURLWithPath: plan.executablePath).lastPathComponent
        var fields = baseFields(
            exitCode: exitCode,
            error: cleanedError,
            image: image,
            executable: executable,
            plan: plan
        )

        if let missingExecutable = missingExecutable(in: cleanedError) {
            fields["docker_failure_kind"] = "provider_executable_missing"
            fields["missing_executable"] = missingExecutable
            return DockerRuntimeFailureDiagnostic(
                stopReason: TaskRunStopReason.dockerProviderExecutableMissing.rawValue,
                message: """
                Missing provider executable "\(missingExecutable)" inside Docker image \(image). ASTRA started Docker, but Docker could not exec the provider command in the container. Build or select an ASTRA-ready image that includes the provider CLI on PATH, or set the container runtime executable to a valid path.
                """,
                auditFields: fields
            )
        }

        if dockerDaemonUnavailable(lower) {
            fields["docker_failure_kind"] = "daemon_unavailable"
            return DockerRuntimeFailureDiagnostic(
                stopReason: TaskRunStopReason.dockerDaemonUnavailable.rawValue,
                message: "Docker is not available to run image \(image). Start Docker Desktop, verify the local Docker context, then retry the task.",
                auditFields: fields
            )
        }

        if imageUnavailable(lower) {
            fields["docker_failure_kind"] = "image_unavailable"
            return DockerRuntimeFailureDiagnostic(
                stopReason: TaskRunStopReason.dockerImageUnavailable.rawValue,
                message: "Docker could not load image \(image). Build or pull the image, then retry the task.",
                auditFields: fields
            )
        }

        if mountFailed(lower) {
            fields["docker_failure_kind"] = "mount_failed"
            return DockerRuntimeFailureDiagnostic(
                stopReason: TaskRunStopReason.dockerMountFailed.rawValue,
                message: "Docker could not mount one of the ASTRA workspace paths into image \(image). Review the Docker failure diagnostic, fix the mount or sharing permission, then retry.",
                auditFields: fields
            )
        }

        fields["docker_failure_kind"] = "launch_failed"
        return DockerRuntimeFailureDiagnostic(
            stopReason: TaskRunStopReason.dockerLaunchFailed.rawValue,
            message: "Docker could not start image \(image). Review the Docker failure diagnostic for the daemon error, then retry the task.",
            auditFields: fields
        )
    }

    private static func baseFields(
        exitCode: Int,
        error: String,
        image: String,
        executable: String,
        plan: AgentRuntimeProcessLaunchPlan
    ) -> [String: String] {
        var fields = plan.commandPlannedFields
        fields["reason"] = "docker_runtime_launch_failed"
        fields["runtime"] = plan.runtime.rawValue
        fields["docker_exit_code"] = String(exitCode)
        fields["container_image"] = image
        fields["container_executable"] = executable
        fields["docker_error"] = clipped(error, limit: 1_400)
        return fields
    }

    private static func looksLikeDockerLaunchFailure(_ lower: String) -> Bool {
        [
            "docker:",
            "cannot connect to the docker daemon",
            "failed to connect to the docker api",
            "runc create failed",
            "failed to create shim task",
            "error during container init",
            "unable to start container process",
            "invalid mount config",
            "mounts denied",
            "no such image",
            "unable to find image",
            "pull access denied"
        ].contains { lower.contains($0) }
    }

    private static func missingExecutable(in error: String) -> String? {
        let lower = error.lowercased()
        guard lower.contains("exec: \""),
              lower.contains("error during container init"),
              lower.contains("unable to start container process"),
              lower.contains("executable file not found in $path")
                || lower.contains("no such file or directory") else {
            return nil
        }
        let marker = "exec: \""
        guard let start = error.range(of: marker) else { return nil }
        let tail = error[start.upperBound...]
        guard let end = tail.firstIndex(of: "\"") else { return nil }
        let executable = tail[..<end].trimmingCharacters(in: .whitespacesAndNewlines)
        return executable.isEmpty ? nil : String(executable)
    }

    private static func dockerDaemonUnavailable(_ lower: String) -> Bool {
        lower.contains("cannot connect to the docker daemon")
            || lower.contains("failed to connect to the docker api")
            || lower.contains("is the docker daemon running")
            || lower.contains("docker daemon is not running")
    }

    private static func imageUnavailable(_ lower: String) -> Bool {
        lower.contains("no such image")
            || lower.contains("unable to find image")
            || lower.contains("pull access denied")
            || lower.contains("repository does not exist")
            || lower.contains("manifest unknown")
    }

    private static func mountFailed(_ lower: String) -> Bool {
        lower.contains("invalid mount config")
            || lower.contains("mounts denied")
            || lower.contains("mount denied")
    }

    private static func oneLine(_ value: String) -> String {
        value
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func clean(_ value: String?) -> String? {
        let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func clipped(_ value: String, limit: Int) -> String {
        guard value.count > limit else { return value }
        let end = value.index(value.startIndex, offsetBy: limit)
        return String(value[..<end]) + " [truncated]"
    }
}

enum DockerWorkspaceMCPProjection {
    static let serverID = "astra_workspace"
    static let toolName = "workspace_shell"
    static let providerToolPermission = "mcp__\(serverID)__\(toolName)"
    static let copilotObservedToolName = "\(serverID)-\(toolName)"
    static let copilotPermissionPattern = "\(serverID)(\(toolName))"
    static let managedJobToolNames = [
        "workspace_job_start",
        "workspace_job_status",
        "workspace_job_tail",
        "workspace_job_cancel",
        "workspace_job_wait"
    ]
    static let toolNames = [toolName] + managedJobToolNames

    static func isEnabled(for environment: WorkspaceExecutionEnvironment) -> Bool {
        environment.workspaceCommandsRunInsideContainer
    }

    static func supportsHostProviderWorkspaceExecutor(runtime: AgentRuntimeID, executablePath: String = "") -> Bool {
        AgentRuntimeCapabilityProfileService
            .profile(for: runtime, executablePath: executablePath)
            .canDeliverDockerWorkspaceShell
    }

    static func runtimeSupportToolDescriptor(for runtime: AgentRuntimeID) -> ProviderRuntimeSupportToolDescriptor? {
        runtimeSupportToolDescriptors(for: runtime).first
    }

    static func runtimeSupportToolDescriptors(for runtime: AgentRuntimeID) -> [ProviderRuntimeSupportToolDescriptor] {
        runtimeSupportToolDescriptors(runtimeProfile: AgentRuntimeCapabilityProfileService.profile(for: runtime, executablePath: ""))
    }

    static func runtimeSupportToolDescriptors(
        runtimeProfile: AgentRuntimeCapabilityProfile
    ) -> [ProviderRuntimeSupportToolDescriptor] {
        guard runtimeProfile.canDeliverDockerWorkspaceShellMCP else { return [] }
        return runtimeSupportToolDescriptors()
    }

    private static func runtimeSupportToolDescriptors() -> [ProviderRuntimeSupportToolDescriptor] {
        return toolNames.map { tool in
            ProviderRuntimeSupportToolDescriptor(
                name: providerToolPermission(for: tool),
                purpose: runtimeSupportPurpose(for: tool),
                allowedInputKeys: allowedInputKeys(for: tool),
                deniedInputKeys: deniedInputKeys(for: tool),
                maxSummaryLength: 2_000
            )
        }
    }

    static func isObservedWorkspaceTool(_ observedToolName: String, runtime: AgentRuntimeID) -> Bool {
        canonicalToolName(fromObservedToolName: observedToolName, runtime: runtime) != nil
    }

    static func canonicalToolName(fromObservedToolName observedToolName: String, runtime: AgentRuntimeID) -> String? {
        let normalized = observedToolName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalized.isEmpty else { return nil }
        for tool in toolNames {
            let commonNames: Set<String> = [
                providerToolPermission(for: tool).lowercased(),
                "\(serverID).\(tool)".lowercased(),
                "\(serverID)/\(tool)".lowercased(),
                tool.lowercased()
            ]
            if commonNames.contains(normalized) {
                return tool
            }
            if runtime == .copilotCLI,
               normalized == copilotObservedToolName(for: tool).lowercased()
                    || normalized == copilotPermissionPattern(for: tool).lowercased() {
                return tool
            }
        }
        return nil
    }

    static func manifestServer() -> RunPermissionManifest.MCPServer {
        RunPermissionManifest.MCPServer(
            id: serverID,
            packageID: "astra-builtin",
            displayName: "ASTRA Workspace Shell",
            transport: PluginMCPServer.Transport.stdio.rawValue,
            allowedTools: toolNames,
            excludedTools: [],
            resourcesEnabled: false,
            promptsEnabled: false,
            trustLevel: PluginMCPServer.TrustLevel.high.rawValue
        )
    }

    static func resolvedServer(
        task: AgentTask,
        environment: WorkspaceExecutionEnvironment,
        currentDirectory: String,
        runID: UUID?
    ) -> MCPRuntimeProjection.ResolvedServer? {
        guard isEnabled(for: environment) else { return nil }
        return MCPRuntimeProjection.ResolvedServer(
            packageID: "astra-builtin",
            server: PluginMCPServer(
                id: serverID,
                displayName: "ASTRA Workspace Shell",
                transport: .stdio,
                command: astraWorkspaceToolPath(),
                arguments: [],
                environmentKeys: environmentKeys,
                allowedTools: toolNames,
                trustLevel: .high
            ),
            permittedEnvironmentKeys: Set(environmentKeys)
        )
    }

    static func environmentVariables(
        task: AgentTask,
        environment: WorkspaceExecutionEnvironment,
        currentDirectory: String,
        runID: UUID?,
        workspaceAccess: TaskExecutionResourceAccess = .exclusive,
        dockerRuntime: DockerRuntimeResolution = DockerRuntimeResolver.resolve() ?? .environmentLookup,
        localDockerEndpoint: String? = nil
    ) -> [String: String] {
        guard isEnabled(for: environment),
              let image = environment.image,
              !image.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return [:]
        }
        let mounts = DockerExecutionPlanner.mountPlan(
            currentDirectory: currentDirectory,
            environment: environment,
            task: task,
            workspaceAccess: workspaceAccess
        )
        let mapper = ExecutionEnvironmentPathMapper(mounts: mounts)
        let workdir = mapper.containerPath(forHostPath: currentDirectory) ?? environment.containerWorkingDirectory
        let containerEnv = DockerExecutionPlanner.credentialProjectionEnvironment(environment: environment, taskID: task.id)
        let jobRootHost = jobRootHostPath(task: task)
        let jobRootContainer = mapper.containerPath(forHostPath: jobRootHost)
            ?? (workdir as NSString).appendingPathComponent(".astra/tasks/\(String(task.id.uuidString.prefix(8)))/jobs")
        var variables = [
            "ASTRA_WORKSPACE_DOCKER_EXECUTABLE": dockerRuntime.usesEnvironmentLookup
                ? "docker"
                : dockerRuntime.executablePath,
            "ASTRA_WORKSPACE_DOCKER_IMAGE": image,
            "ASTRA_WORKSPACE_DOCKER_CONTAINER": containerName(taskID: task.id),
            "ASTRA_WORKSPACE_DOCKER_WORKDIR": workdir,
            "ASTRA_WORKSPACE_DOCKER_NETWORK": environment.networkMode,
            "ASTRA_WORKSPACE_DOCKER_MOUNTS": mountsJSON(mounts),
            "ASTRA_WORKSPACE_DOCKER_ENV": containerEnvironmentJSON(containerEnv),
            "ASTRA_WORKSPACE_TASK_ID": task.id.uuidString,
            "ASTRA_WORKSPACE_RUN_ID": runID?.uuidString ?? "run",
            "ASTRA_WORKSPACE_JOB_ROOT_HOST": jobRootHost,
            "ASTRA_WORKSPACE_JOB_ROOT_CONTAINER": jobRootContainer
        ]
        if let dockerConfigDirectory = taskScopedDockerConfigDirectory(task: task, runID: runID) {
            variables["DOCKER_CONFIG"] = dockerConfigDirectory
        }
        // The tool's Docker client config is empty, so on its own it would use
        // the default socket path. Naming the endpoint the launch check found
        // keeps it on the same daemon when that path belongs to another one,
        // or to none (Colima, Rancher Desktop and Podman may not create it).
        // The key is ASTRA's own, so a capability's `DOCKER_HOST` cannot stand
        // in for the endpoint that was checked.
        if let localDockerEndpoint, DockerContextProbe.isLocalEndpoint(localDockerEndpoint) {
            variables[dockerEndpointEnvironmentKey] = localDockerEndpoint
        }
        return variables
    }

    static func removingNativeShellTools(_ tools: [String]) -> [String] {
        tools.filter { !isNativeShellTool($0) }
    }

    /// One container serves a task across its runs. An imported workspace keeps
    /// its task IDs, so the name also says which copy of ASTRA it belongs to.
    static func containerName(taskID: UUID, app: String = WorkspaceContainerSpecification.currentApp) -> String {
        "astra-\(app)-\(taskID.uuidString.lowercased())"
    }

    /// Nil when the run's project commands do not use a container of their own.
    static func containerName(
        for environment: WorkspaceExecutionEnvironment, taskID: UUID, app: String = WorkspaceContainerSpecification.currentApp
    ) -> String? {
        isEnabled(for: environment) ? containerName(taskID: taskID, app: app) : nil
    }

    static func providerToolPermission(for tool: String) -> String {
        "mcp__\(serverID)__\(tool)"
    }

    static func copilotObservedToolName(for tool: String) -> String {
        "\(serverID)-\(tool)"
    }

    static func copilotPermissionPattern(for tool: String) -> String {
        "\(serverID)(\(tool))"
    }

    private static func runtimeSupportPurpose(for tool: String) -> String {
        switch tool {
        case "workspace_shell":
            return "Run short project shell commands inside ASTRA's selected Docker workspace container."
        case "workspace_job_start":
            return "Start durable long-running project commands inside ASTRA's selected Docker workspace container."
        case "workspace_job_status":
            return "Read status for durable ASTRA-managed Docker workspace jobs."
        case "workspace_job_tail":
            return "Read stdout or stderr logs for durable ASTRA-managed Docker workspace jobs."
        case "workspace_job_cancel":
            return "Cancel durable ASTRA-managed Docker workspace jobs."
        case "workspace_job_wait":
            return "Briefly wait for durable ASTRA-managed Docker workspace jobs without owning their full runtime."
        default:
            return "Use ASTRA's Docker workspace executor."
        }
    }

    private static func allowedInputKeys(for tool: String) -> [String] {
        switch tool {
        case "workspace_shell":
            return ["command", "timeout_seconds"]
        case "workspace_job_start":
            return ["command", "timeout_seconds", "label", "progress_probe"]
        case "workspace_job_status", "workspace_job_cancel":
            return ["job_id"]
        case "workspace_job_tail":
            return ["job_id", "stream", "lines"]
        case "workspace_job_wait":
            return ["job_id", "max_wait_seconds"]
        default:
            return []
        }
    }

    private static func deniedInputKeys(for tool: String) -> [String] {
        let allowed = Set(allowedInputKeys(for: tool) + ["cmd"])
        return ProviderRuntimeSupportToolDescriptor.defaultDeniedActionInputKeys.filter {
            !allowed.contains($0)
        }
    }

    private static func jobRootHostPath(task: AgentTask) -> String {
        let taskFolder = TaskWorkspaceAccess(task: task).taskFolder.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !taskFolder.isEmpty else { return "" }
        return (taskFolder as NSString).appendingPathComponent("jobs")
    }

    private static let environmentKeys = [
        "ASTRA_WORKSPACE_DOCKER_EXECUTABLE",
        "ASTRA_WORKSPACE_DOCKER_IMAGE",
        "ASTRA_WORKSPACE_DOCKER_CONTAINER",
        "ASTRA_WORKSPACE_DOCKER_WORKDIR",
        "ASTRA_WORKSPACE_DOCKER_NETWORK",
        "ASTRA_WORKSPACE_DOCKER_MOUNTS",
        "ASTRA_WORKSPACE_DOCKER_ENV",
        "ASTRA_WORKSPACE_TASK_ID",
        "ASTRA_WORKSPACE_RUN_ID",
        "ASTRA_WORKSPACE_JOB_ROOT_HOST",
        "ASTRA_WORKSPACE_JOB_ROOT_CONTAINER",
        "DOCKER_CONFIG",
        dockerEndpointEnvironmentKey
    ]

    static let dockerEndpointEnvironmentKey = "ASTRA_WORKSPACE_DOCKER_HOST"

    private struct MountPayload: Codable {
        var hostPath: String
        var containerPath: String
        var access: String
        var role: String
    }

    static func astraWorkspaceToolPath() -> String {
        (RuntimePathResolver.astraToolsPath as NSString).appendingPathComponent("astra-workspace")
    }

    static func mountsJSON(_ mounts: [ExecutionEnvironmentMount]) -> String {
        let payload = mounts.map {
            MountPayload(
                hostPath: $0.hostPath,
                containerPath: $0.containerPath,
                access: $0.access.rawValue,
                role: $0.role.rawValue
            )
        }
        guard let data = try? JSONEncoder().encode(payload),
              let json = String(data: data, encoding: .utf8) else {
            return "[]"
        }
        return json
    }

    private static func containerEnvironmentJSON(_ environment: [String: String]) -> String {
        guard !environment.isEmpty,
              let data = try? JSONEncoder().encode(environment),
              let json = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return json
    }

    static func taskScopedDockerConfigDirectory(
        task: AgentTask,
        runID: UUID?,
        fileManager: FileManager = .default
    ) -> String? {
        let taskFolder = TaskWorkspaceAccess(task: task).taskFolder.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !taskFolder.isEmpty else { return nil }
        let directory = URL(fileURLWithPath: taskFolder, isDirectory: true)
            .appendingPathComponent(".runtime", isDirectory: true)
            .appendingPathComponent("docker-client", isDirectory: true)
            .appendingPathComponent(String((runID?.uuidString ?? "run").prefix(8)), isDirectory: true)
        let configFile = directory.appendingPathComponent("config.json", isDirectory: false)
        do {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
            if !fileManager.fileExists(atPath: configFile.path) {
                try #"{"auths":{}}"#
                    .appending("\n")
                    .write(to: configFile, atomically: true, encoding: .utf8)
            }
            return directory.standardizedFileURL.path
        } catch {
            AppLogger.audit(.workerBlocked, category: "Worker", taskID: task.id, fields: [
                "reason": "docker_client_config_prepare_failed",
                "run_id": runID?.uuidString ?? "",
                "path": directory.path,
                "error": error.localizedDescription
            ], level: .error)
            return nil
        }
    }

    private static func isNativeShellTool(_ tool: String) -> Bool {
        let base = tool
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: "(", maxSplits: 1, omittingEmptySubsequences: true)
            .first
            .map(String.init)?
            .lowercased() ?? ""
        return base == "bash" || base == "shell"
    }
}
