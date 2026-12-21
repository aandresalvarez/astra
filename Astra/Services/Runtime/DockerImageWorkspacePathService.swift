import Foundation
import ASTRACore

protocol DockerImageWorkspacePathResolving: Sendable {
    /// `nil` when Docker did not answer.
    func workspace(inImage image: String) async -> DockerImageWorkspace?
}

/// What an image offers a project that will run in it.
enum DockerImageWorkspace: Equatable, Sendable {
    /// Where the checkout goes when the project does not say.
    case folder(String)
    /// The image has no `sh`, so ASTRA cannot run commands in it. It stays on
    /// the Mac after a download or a build that ended this way.
    case noShell
}

/// A plain Dockerfile does not say where the project goes. Its image does: the
/// working directory, when nothing is there. When something is, mounting the
/// checkout would hide files the image needs, so it goes to `/workspace`.
struct DockerImageWorkspacePathService: DockerImageWorkspacePathResolving {
    /// Exit 0: the folder is empty. Exit 1: it is not, or there is none to
    /// ask about. Exit 2: the image's user may not read it.
    static let emptyFolderScript = #"[ -n "$0" ] || exit 1; entries=$(ls -A "$0") || exit 2; [ -z "$entries" ]"#

    /// An image never changes under its ID, so each is asked once.
    private actor Answers {
        static let shared = Answers()
        private var known: [String: DockerImageWorkspace] = [:]
        func workspace(for imageID: String) -> DockerImageWorkspace? { known[imageID] }
        func remember(_ workspace: DockerImageWorkspace, for imageID: String) { known[imageID] = workspace }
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

    func workspace(inImage image: String) async -> DockerImageWorkspace? {
        guard DockerExecutionPlanner.isSafeDockerImageReference(image),
              let resolved = resolveDockerRuntime(environmentProvider()),
              case .local(let context) = await DockerContextProbe.resolve(runner: runner, dockerRuntime: resolved)
        else { return nil }
        let dockerRuntime = context.pinning(resolved)
        let inspected = await runner.run(
            path: dockerRuntime.executablePath,
            args: ["image", "inspect", "--format", "{{.Id}}\t{{json .Config}}", image],
            timeout: 5,
            environment: dockerRuntime.environment
        )
        guard inspected.isSuccess else { return nil }
        let fields = inspected.stdout.trimmingCharacters(in: .newlines)
            .split(separator: "\t", maxSplits: 1).map(String.init)
        guard let imageID = fields.first, !imageID.isEmpty else { return nil }
        if let known = await Answers.shared.workspace(for: imageID) { return known }
        let workingDirectory = fields.count > 1 ? Self.workingDirectory(inConfig: fields[1]) : nil

        // The ID and not the name: a build can move the name to another image
        // between the two questions, and the answer is kept for this one.
        let listing = await runner.run(
            path: dockerRuntime.executablePath,
            args: Self.emptyFolderArguments(image: imageID, folder: workingDirectory ?? ""),
            timeout: DockerImagePreparationService.shellCheckTimeout,
            environment: dockerRuntime.environment
        )
        guard case .exited(let code) = listing.outcome else { return nil }
        let answer: DockerImageWorkspace
        if code == 127 || DockerImagePreparationService.reportsMissingShell(listing.stderr) {
            answer = .noShell
        } else if (0...2).contains(code) {
            answer = .folder(code == 0 ? workingDirectory ?? ContainerWorkspacePath.fallback : ContainerWorkspacePath.fallback)
        } else {
            // Docker's own failure, which says nothing about the image.
            return nil
        }
        await Answers.shared.remember(answer, for: imageID)
        return answer
    }

    /// Read from the whole configuration: many images name no working
    /// directory, and Docker fails a template that asks for a missing key.
    private static func workingDirectory(inConfig json: String) -> String? {
        struct Config: Decodable {
            var workingDirectory: String?
            enum CodingKeys: String, CodingKey { case workingDirectory = "WorkingDir" }
        }
        let config = try? JSONDecoder().decode(Config.self, from: Data(json.utf8))
        return config?.workingDirectory.flatMap(ContainerWorkspacePath.normalized)
    }

    /// No network, no mounts, no download, and never the image's own program.
    static func emptyFolderArguments(image: String, folder: String) -> [String] {
        ["run", "--rm", "--pull", "never", "--network", "none", "--entrypoint", "sh", image, "-c", emptyFolderScript, folder]
    }
}
