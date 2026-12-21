import Foundation
import ASTRACore

struct DockerImagePreparationSummary: Equatable, Sendable {
    var image: String
    var imageID: String?
    /// False when the image was already on this Mac.
    var downloaded: Bool
}

enum DockerImagePreparationError: LocalizedError, Equatable, Sendable {
    case invalidReference(String)
    case cliMissing
    case unavailable(String)
    case unsafeRemoteContext(String)
    case downloadFailed(image: String, detail: String)
    case noShell(String)
    case checkFailed(image: String, detail: String)
    case timedOut(String)
    case cancelled

    var errorDescription: String? {
        switch self {
        case .invalidReference(let image):
            return "\"\(image)\" is not an image name ASTRA can use. Write it as Docker does, for example python:3.12 or ghcr.io/org/tool:1.4."
        case .cliMissing:
            return "Docker was not found on this Mac. Install or open Docker, then try again."
        case .unavailable(let detail):
            return detail.isEmpty ? "Docker is not running. Open it, then try again." : "Docker is not available: \(detail)"
        case .unsafeRemoteContext(let detail):
            return detail
        case .downloadFailed(let image, let detail):
            // Registries give the same answer for a wrong name and a private
            // image, in a sentence that says little. Both fixes fit in one line.
            let lower = detail.lowercased()
            if lower.contains("denied") || lower.contains("unauthorized") || lower.contains("authentication") {
                return "Docker could not download \(image). Check the name. If the image is private, "
                    + "sign in with `docker login` in Terminal and try again."
            }
            return "Docker could not download \(image): \(detail)"
        case .noShell(let image):
            return "The image \(image) has no shell (sh). ASTRA runs project commands through a shell, so choose an image that includes one."
        case .checkFailed(let image, let detail):
            return "Docker could not start \(image): \(detail)"
        case .timedOut(let image):
            return "Docker did not finish getting \(image) ready in time. Check the connection and try again."
        case .cancelled:
            return "Getting the image ready was cancelled."
        }
    }
}

protocol DockerImagePreparing: Sendable {
    func prepareImage(_ image: String) async -> Result<DockerImagePreparationSummary, DockerImagePreparationError>
}

/// Makes an image a person named usable as a workspace container: checks the
/// reference, downloads it when this Mac does not have it, and proves it can
/// run a shell before ASTRA saves it as an environment.
///
/// Docker runs with the person's own client configuration here, so their
/// registry sign-ins and credential helpers apply to the download.
struct DockerImagePreparationService: DockerImagePreparing {
    static let shellCheckTimeout: TimeInterval = 60

    private let runner: any BinaryRunner
    private let environmentProvider: @Sendable () -> [String: String]
    private let downloadTimeout: TimeInterval
    private let resolveDockerRuntime: @Sendable ([String: String]) -> DockerRuntimeResolution?

    init(
        runner: any BinaryRunner = ProcessBinaryRunner(),
        environment: [String: String]? = nil,
        downloadTimeout: TimeInterval = 30 * 60,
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
        self.downloadTimeout = downloadTimeout
        self.resolveDockerRuntime = resolveDockerRuntime
    }

    func prepareImage(_ image: String) async -> Result<DockerImagePreparationSummary, DockerImagePreparationError> {
        let reference = image.trimmingCharacters(in: .whitespacesAndNewlines)
        guard DockerExecutionPlanner.isSafeDockerImageReference(reference) else {
            return .failure(.invalidReference(reference))
        }
        // The lock is shared with builds: a build and a download of one tag
        // must not race to decide what that tag points at.
        return await DockerImageBuildLock.shared.withLock(image: DockerImageReference.canonicalName(for: reference)) {
            await prepareWithoutLock(reference)
        } ?? .failure(.cancelled)
    }

    static func shellCheckArguments(image: String) -> [String] {
        ["run", "--rm", "--pull", "never", "--network", "none", "--entrypoint", "sh", image, "-c", "exit 0"]
    }

    private func prepareWithoutLock(
        _ image: String
    ) async -> Result<DockerImagePreparationSummary, DockerImagePreparationError> {
        guard var dockerRuntime = resolveDockerRuntime(environmentProvider()) else {
            return .failure(.cliMissing)
        }
        switch await DockerContextProbe.resolve(runner: runner, dockerRuntime: dockerRuntime) {
        case .local(let context):
            dockerRuntime = context.pinning(dockerRuntime)
        case .remote(let detail):
            return .failure(.unsafeRemoteContext(detail))
        case .failed(let result) where result.outcome == .timedOut:
            return .failure(.unavailable("it did not answer in time."))
        case .failed(let result):
            return .failure(Self.error(from: result, image: image) { .unavailable($0) })
        }

        var downloaded = false
        let lookup = await inspectImage(image, dockerRuntime: dockerRuntime)
        // No answer is not "missing": downloading then would replace a clear
        // reason with a misleading registry error for an image that is here,
        // or replace that image with the registry's version of the same tag.
        switch lookup.outcome {
        case .exited where lookup.isSuccess || DockerImageInventoryService.reportsMissingImage(lookup.stderr):
            break
        case .exited:
            return .failure(Self.error(from: lookup, image: image) { .unavailable($0) })
        case .timedOut:
            return .failure(.unavailable("it did not answer in time."))
        case .cancelled, .launchFailed:
            return .failure(Self.error(from: lookup, image: image) { .unavailable($0) })
        }
        var imageID = Self.imageID(from: lookup)
        if !lookup.isSuccess {
            let pull = await runner.run(
                path: dockerRuntime.executablePath,
                args: ["pull", image],
                timeout: downloadTimeout,
                environment: dockerRuntime.environment
            )
            guard pull.isSuccess else {
                return .failure(Self.error(from: pull, image: image) { .downloadFailed(image: image, detail: $0) })
            }
            downloaded = true
            imageID = Self.imageID(from: await inspectImage(image, dockerRuntime: dockerRuntime))
        }

        let shell = await runner.run(
            path: dockerRuntime.executablePath,
            args: Self.shellCheckArguments(image: image),
            timeout: Self.shellCheckTimeout,
            environment: dockerRuntime.environment
        )
        guard shell.isSuccess else {
            if Self.reportsMissingShell(shell.stderr.isEmpty ? shell.stdout : shell.stderr) {
                return .failure(.noShell(image))
            }
            return .failure(Self.error(from: shell, image: image) { .checkFailed(image: image, detail: $0) })
        }
        return .success(DockerImagePreparationSummary(image: image, imageID: imageID, downloaded: downloaded))
    }

    private func inspectImage(_ image: String, dockerRuntime: DockerRuntimeResolution) async -> RunResult {
        await runner.run(
            path: dockerRuntime.executablePath,
            args: ["image", "inspect", "--format", "{{.Id}}", image],
            timeout: 5,
            environment: dockerRuntime.environment
        )
    }

    private static func imageID(from result: RunResult) -> String? {
        guard result.isSuccess else { return nil }
        let imageID = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        return imageID.isEmpty ? nil : imageID
    }

    static func reportsMissingShell(_ output: String) -> Bool {
        let lower = output.lowercased()
        let namesShell = lower.contains("exec: \"sh\"") || lower.contains("exec: sh:")
            || lower.contains("executable file `sh` not found") // crun, which Podman uses
        return namesShell
            && (lower.contains("executable file") || lower.contains("no such file or directory"))
    }

    private static func error(
        from result: RunResult,
        image: String,
        exited: (String) -> DockerImagePreparationError
    ) -> DockerImagePreparationError {
        switch result.outcome {
        case .timedOut:
            return .timedOut(image)
        case .cancelled:
            return .cancelled
        case .launchFailed:
            return .unavailable(lastLine(result.launchError ?? "Docker could not launch."))
        case .exited:
            let detail = lastLine(result.stderr.isEmpty ? result.stdout : result.stderr)
            let lower = detail.lowercased()
            if lower.contains("docker daemon") || lower.contains("cannot connect") || lower.contains("error during connect") {
                return .unavailable(detail)
            }
            return exited(detail.isEmpty ? "Docker exited with code \(result.exitCode ?? -1)." : detail)
        }
    }

    /// Docker prints progress first and the reason last, sometimes followed by
    /// a pointer to its own help.
    static func lastLine(_ text: String) -> String {
        text.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .last { !$0.isEmpty && !$0.hasPrefix("Run 'docker ") } ?? ""
    }
}
