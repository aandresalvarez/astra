import Foundation
import ASTRACore

struct DockerImageBuildRequest: Equatable, Sendable {
    var image: String
    var dockerfilePath: String
    /// The build context.
    var sourcePath: String
    /// The stage to build. `nil` builds the last one.
    var target: String? = nil
    var buildArguments: [String: String] = [:]
    /// The folder whose definition asks for this build. `nil` when the paths
    /// are the caller's own and not a project file's.
    var workspaceFolder: String? = nil
    /// The files the definition was read from, when reading it again takes
    /// Docker's Compose plugin, and what they held.
    var definitionFiles: [String]? = nil
    var definitionFingerprint: String? = nil
    /// Set when the dev container build tool makes the image, with the
    /// definition's features in it. `dockerfilePath` is then empty when the
    /// features go on a ready-made image.
    var features: ExecutionEnvironmentFeatureBuild? = nil

    /// Whether the project still asks for this build. An edited file would go
    /// under the tag of the definition it replaced, which pinned tasks use, and
    /// a moved link could take the build outside the workspace folder.
    ///
    /// Whether the build tool is installed is not the project's to say, so the
    /// files are read the way this request read them.
    var matchesItsDefinition: Bool {
        guard let workspaceFolder else { return true }
        if let definitionFiles {
            // The same bytes in the same files are the same definition, and
            // the tag is the one that definition gives. A saved copy may have
            // come with an imported workspace: without the tag check it could
            // name any image, and the build would put the project's own under it.
            // Such a definition has no features built in, so one that lists
            // them was not read from the project.
            let contents = definitionFiles.compactMap { ContainerDefinitionResolver.read($0, fileManager: .default) }
            guard features == nil, let definitionFingerprint, definitionFiles.contains(dockerfilePath), contents.count == definitionFiles.count,
                  ContainerDefinitionFingerprint.content(contents) == definitionFingerprint,
                  target.map(ContainerDefinitionResolver.isStageName) ?? true,
                  buildArguments.keys.allSatisfy(DevContainerFile.isVariableName) else { return false }
            return image == ContainerDefinitionFingerprint.image(
                folder: workspaceFolder, fingerprint: definitionFingerprint, target: target, context: sourcePath, arguments: buildArguments
            ) && (definitionFiles + [dockerfilePath, sourcePath]).allSatisfy { ContainerDefinitionResolver.isInside($0, workspaceFolder) }
        }
        return ContainerDefinitionResolver.definitions(folder: workspaceFolder, title: "", featureTool: features != nil).contains { definition in
            if DockerImageBuildRequest(environment: definition.environment) == self { return true }
            // The same build, at a stage the person chose.
            return definition.environment.choosing(stage: target).flatMap(DockerImageBuildRequest.init(environment:)) == self
        }
    }

    var featureBuild: DevContainerFeatureBuild? {
        features.map {
            DevContainerFeatureBuild(
                image: image, features: $0, dockerfilePath: dockerfilePath.isEmpty ? nil : dockerfilePath,
                contextPath: dockerfilePath.isEmpty ? nil : sourcePath, target: target, arguments: buildArguments
            )
        }
    }

    var dockerArguments: [String] {
        var arguments = ["build", "-t", image, "-f", dockerfilePath]
        if let target { arguments += ["--target", target] }
        for key in buildArguments.keys.sorted() {
            arguments += ["--build-arg", "\(key)=\(buildArguments[key] ?? "")"]
        }
        return arguments + [sourcePath]
    }
}

extension DockerImageBuildRequest {
    /// The build a project's definition asks for, or `nil` when the
    /// environment runs an image as it is.
    init?(environment: WorkspaceExecutionEnvironment) {
        guard environment.isProjectDefinition, let image = environment.image else { return nil }
        if let features = environment.featureBuild, features.baseImage != nil, let folder = environment.sourcePath {
            self.init(image: image, dockerfilePath: "", sourcePath: folder, workspaceFolder: folder, features: features)
            return
        }
        guard let dockerfilePath = environment.dockerfilePath,
              let contextPath = environment.buildContextPath ?? environment.sourcePath else { return nil }
        self.init(
            image: image,
            dockerfilePath: dockerfilePath,
            sourcePath: contextPath,
            target: environment.buildTarget,
            buildArguments: environment.buildArguments ?? [:],
            workspaceFolder: environment.sourcePath,
            definitionFiles: environment.definitionFiles,
            definitionFingerprint: environment.definitionFiles == nil ? nil : environment.configFingerprint,
            features: environment.featureBuild
        )
    }
}

struct DockerImageBuildSummary: Equatable, Sendable {
    var image: String
}

enum DockerImageBuildError: LocalizedError, Equatable, Sendable {
    case cliMissing
    case unavailable(String)
    case unsafeRemoteContext(String)
    case failed(String)
    case timedOut
    case cancelled
    case launchFailed(String)

    var errorDescription: String? {
        switch self {
        case .cliMissing:
            return "Docker CLI was not found. Install or reopen Docker Desktop, then build again."
        case .unavailable:
            return "Docker is not connected. Start Docker Desktop, then build again."
        case .unsafeRemoteContext(let detail):
            return detail
        case .failed(let detail):
            return "Docker build failed. \(detail)"
        case .timedOut:
            return "Docker build timed out."
        case .cancelled:
            return "Docker build was cancelled."
        case .launchFailed(let detail):
            return "Docker could not start. \(detail)"
        }
    }
}

protocol DockerImageBuilding: Sendable {
    func buildImage(_ request: DockerImageBuildRequest) async -> Result<DockerImageBuildSummary, DockerImageBuildError>
}

/// Docker tags are mutable daemon-wide names. Two independent UI surfaces can
/// otherwise build the same tag concurrently and recovery may verify whichever
/// build happened to finish last. Keep the lock shared across all build-service
/// instances, but scope it to the canonical image reference so unrelated images
/// can still build concurrently.
actor DockerImageBuildLock {
    static let shared = DockerImageBuildLock()

    private var heldImages: Set<String> = []
    private var waiters: [String: [(id: UUID, continuation: CheckedContinuation<Bool, Never>)]] = [:]

    /// Nil when the caller was cancelled while it waited for its turn. The
    /// work ahead of it can take half an hour, and nothing was started.
    func withLock<T: Sendable>(image: String, operation: @Sendable () async -> T) async -> T? {
        guard await acquire(image) else { return nil }
        let result = await operation()
        release(image)
        return result
    }

    private func acquire(_ image: String) async -> Bool {
        if heldImages.insert(image).inserted { return true }
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else { return continuation.resume(returning: false) }
                waiters[image, default: []].append((id, continuation))
            }
        } onCancel: {
            Task { await self.stopWaiting(id, for: image) }
        }
    }

    /// Does nothing when the lock was already handed to that waiter.
    private func stopWaiting(_ id: UUID, for image: String) {
        guard let index = waiters[image]?.firstIndex(where: { $0.id == id }) else { return }
        waiters[image]?.remove(at: index).continuation.resume(returning: false)
    }

    #if DEBUG
    func waiterCountForTesting(image: String) -> Int { waiters[image]?.count ?? 0 }
    #endif

    private func release(_ image: String) {
        if var imageWaiters = waiters[image], !imageWaiters.isEmpty {
            let next = imageWaiters.removeFirst()
            waiters[image] = imageWaiters
            next.continuation.resume(returning: true)
        } else {
            heldImages.remove(image)
            waiters[image] = nil
        }
    }
}

struct DockerImageBuildService: DockerImageBuilding {
    private let runner: any BinaryRunner
    private let environmentProvider: @Sendable () -> [String: String]
    private let timeout: TimeInterval
    private let resolveDockerRuntime: @Sendable ([String: String]) -> DockerRuntimeResolution?
    /// The dev container build tool, looked for outside the given workspace folder.
    private let featureTool: @Sendable (String?) -> String?

    init(
        runner: any BinaryRunner = ProcessBinaryRunner(),
        environment: [String: String]? = nil,
        environmentProvider: @escaping @Sendable () -> [String: String] = {
            RuntimeProcessEnvironment.enriched()
        },
        timeout: TimeInterval = 30 * 60,
        resolveDockerRuntime: @escaping @Sendable ([String: String]) -> DockerRuntimeResolution? = {
            DockerRuntimeResolver.resolve(environment: $0)
        },
        featureTool: @escaping @Sendable (String?) -> String? = { DevContainerBuildTool.locate(outside: $0) }
    ) {
        self.featureTool = featureTool
        self.runner = runner
        if let environment {
            self.environmentProvider = { environment }
        } else {
            self.environmentProvider = environmentProvider
        }
        self.timeout = timeout
        self.resolveDockerRuntime = resolveDockerRuntime
    }

    func buildImage(_ request: DockerImageBuildRequest) async -> Result<DockerImageBuildSummary, DockerImageBuildError> {
        let lockImage = DockerImageReference.canonicalName(for: request.image)
        return await DockerImageBuildLock.shared.withLock(image: lockImage) {
            await buildImageWithoutLock(request)
        } ?? .failure(.cancelled)
    }

    private func buildImageWithoutLock(_ request: DockerImageBuildRequest) async -> Result<DockerImageBuildSummary, DockerImageBuildError> {
        let environment = environmentProvider()
        guard var dockerRuntime = resolveDockerRuntime(environment) else {
            return .failure(.cliMissing)
        }

        switch await DockerContextProbe.resolve(runner: runner, dockerRuntime: dockerRuntime) {
        case .local(let context):
            // A build uploads the project, so it must reach the daemon that was checked.
            dockerRuntime = context.pinning(dockerRuntime)
        case .remote(let detail):
            return .failure(.unsafeRemoteContext(detail))
        case .failed(let contextResult):
            return .failure(Self.error(from: contextResult))
        }

        // Last thing before Docker reads the files: the wait for another build
        // of this image can be long.
        guard request.matchesItsDefinition else {
            return .failure(.failed("The project's container files changed before the build started. Build again."))
        }
        if let build = request.featureBuild {
            guard let tool = featureTool(request.workspaceFolder) else {
                return .failure(.failed(
                    "This image has dev container features in it, and the dev container build tool is no longer installed on this Mac. "
                        + "Install it with `\(DevContainerBuildTool.installCommand)`, then build again."
                ))
            }
            return await build.run(tool: tool, docker: dockerRuntime, runner: runner, timeout: timeout)
        }
        let result = await runner.run(
            path: dockerRuntime.executablePath,
            args: request.dockerArguments,
            timeout: timeout,
            environment: dockerRuntime.environment
        )
        guard result.isSuccess else {
            return .failure(Self.error(from: result))
        }
        return .success(DockerImageBuildSummary(image: request.image))
    }

    private static func error(from result: RunResult) -> DockerImageBuildError {
        switch result.outcome {
        case .timedOut:
            return .timedOut
        case .cancelled:
            return .cancelled
        case .launchFailed:
            return .launchFailed(shortDetail(result.launchError ?? "Launch failed."))
        case .exited:
            let output = result.stderr.isEmpty ? result.stdout : result.stderr
            let detail = buildErrorLine(output) ?? shortDetail(output)
            if looksLikeDockerUnavailable(detail) {
                return .unavailable(detail)
            }
            return .failed(detail.isEmpty ? "Docker exited with code \(result.exitCode ?? -1)." : detail)
        }
    }

    /// BuildKit prints its progress first and the reason on a line of its own,
    /// for example a stage that does not exist.
    private static func buildErrorLine(_ text: String) -> String? {
        text.split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .last { $0.hasPrefix("ERROR: ") }
            .map { String($0.dropFirst("ERROR: ".count)) }
    }

    private static func shortDetail(_ text: String) -> String {
        text.split(separator: "\n")
            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty } ?? ""
    }

    private static func looksLikeDockerUnavailable(_ detail: String) -> Bool {
        let lower = detail.lowercased()
        return lower.contains("docker daemon")
            || lower.contains("docker api")
            || lower.contains("is the docker daemon running")
            || lower.contains("error during connect")
            || lower.contains("cannot connect")
    }
}
