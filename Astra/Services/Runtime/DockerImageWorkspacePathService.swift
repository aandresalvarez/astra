import Foundation
import ASTRACore

protocol DockerImageWorkspacePathResolving: Sendable {
    /// Where the checkout goes in an image whose project does not say, or
    /// `nil` when Docker did not answer.
    func workspacePath(inImage image: String) async -> String?
}

/// A plain Dockerfile does not say where the project goes. Its image does: the
/// working directory, when nothing is there. When something is, mounting the
/// checkout would hide files the image needs, so it goes to `/workspace`.
struct DockerImageWorkspacePathService: DockerImageWorkspacePathResolving {
    /// Exit 0: the folder is empty. Exit 1: it is not. Exit 2: the image's
    /// user may not read it.
    static let emptyFolderScript = #"entries=$(ls -A "$0") || exit 2; [ -z "$entries" ]"#

    /// An image never changes under its ID, so each is asked once.
    private actor Answers {
        static let shared = Answers()
        private var paths: [String: String] = [:]
        func path(for imageID: String) -> String? { paths[imageID] }
        func remember(_ path: String, for imageID: String) { paths[imageID] = path }
    }

    private let runner: any BinaryRunner
    private let environmentProvider: @Sendable () -> [String: String]
    private let resolveDockerRuntime: @Sendable ([String: String]) -> DockerRuntimeResolution?

    init(
        runner: any BinaryRunner = ProcessBinaryRunner(),
        environment: [String: String]? = nil,
        resolveDockerRuntime: @escaping @Sendable ([String: String]) -> DockerRuntimeResolution? = {
            DockerRuntimeResolver.resolve(environment: $0)
        }
    ) {
        self.runner = runner
        if let environment {
            self.environmentProvider = { environment }
        } else {
            self.environmentProvider = { RuntimeProcessEnvironment.enriched() }
        }
        self.resolveDockerRuntime = resolveDockerRuntime
    }

    func workspacePath(inImage image: String) async -> String? {
        guard DockerExecutionPlanner.isSafeDockerImageReference(image),
              let resolved = resolveDockerRuntime(environmentProvider()),
              case .local(let context) = await DockerContextProbe.resolve(runner: runner, dockerRuntime: resolved)
        else { return nil }
        let dockerRuntime = context.pinning(resolved)
        let inspected = await runner.run(
            path: dockerRuntime.executablePath,
            args: ["image", "inspect", "--format", "{{.Id}}\t{{.Config.WorkingDir}}", image],
            timeout: 5,
            environment: dockerRuntime.environment
        )
        guard inspected.isSuccess else { return nil }
        let fields = inspected.stdout.trimmingCharacters(in: .newlines)
            .split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
        guard let imageID = fields.first, !imageID.isEmpty else { return nil }
        guard fields.count > 1, let workingDirectory = ContainerWorkspacePath.normalized(fields[1]) else {
            return ContainerWorkspacePath.fallback
        }
        if let known = await Answers.shared.path(for: imageID) { return known }

        let listing = await runner.run(
            path: dockerRuntime.executablePath,
            args: Self.emptyFolderArguments(image: image, folder: workingDirectory),
            timeout: DockerImagePreparationService.shellCheckTimeout,
            environment: dockerRuntime.environment
        )
        // 125 is Docker's own failure, which says nothing about the image.
        guard case .exited(let code) = listing.outcome, code != 125 else { return nil }
        let path = code == 0 ? workingDirectory : ContainerWorkspacePath.fallback
        await Answers.shared.remember(path, for: imageID)
        return path
    }

    /// No network, no mounts, no download, and never the image's own program.
    static func emptyFolderArguments(image: String, folder: String) -> [String] {
        ["run", "--rm", "--pull", "never", "--network", "none", "--entrypoint", "sh", image, "-c", emptyFolderScript, folder]
    }
}
