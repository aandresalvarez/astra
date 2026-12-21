import AppKit
import Foundation
import ASTRACore

/// Why there is no Docker to work with, and so what the person can do about it.
enum DockerTrouble: Equatable, Sendable {
    case notInstalled
    case notAnswering(String)
    /// The CLI points at a Docker on another machine.
    case remote(String)

    var detail: String {
        switch self {
        case .notInstalled: return "Docker was not found on this Mac. Install Docker Desktop, OrbStack or another Docker, then try again."
        case .notAnswering(let detail): return detail.isEmpty ? "Docker is not running." : detail
        case .remote(let detail): return detail
        }
    }
}

/// The Docker of this Mac, asked whether it answers and not only whether its
/// command is installed.
struct LocalDockerConnection: Sendable {
    var runner: any BinaryRunner = ProcessBinaryRunner()
    var runtime: @Sendable () -> DockerRuntimeResolution? = { DockerRuntimeResolver.resolve() }

    func connect() async -> Result<DockerRuntimeResolution, DockerTroubleError> {
        guard let docker = runtime() else { return .failure(.init(trouble: .notInstalled)) }
        switch await DockerContextProbe.resolve(runner: runner, dockerRuntime: docker) {
        case .remote(let detail): return .failure(.init(trouble: .remote(detail)))
        case .failed(let result): return .failure(.init(trouble: .notAnswering(Self.detail(result))))
        case .local(let context):
            let pinned = context.pinning(docker)
            // Describing the connection does not use it.
            let answer = await runner.run(
                path: pinned.executablePath,
                args: ["ps", "-q", "--filter", "label=\(WorkspaceContainerSpecification.Label.app)=none"],
                timeout: 15, environment: pinned.environment
            )
            return answer.isSuccess ? .success(pinned) : .failure(.init(trouble: .notAnswering(Self.detail(answer))))
        }
    }

    private static func detail(_ result: RunResult) -> String {
        if result.timedOut { return "Docker did not answer in time." }
        return DockerImagePreparationService.lastLine(result.stderr.isEmpty ? result.stdout : result.stderr)
    }
}

struct DockerTroubleError: Error, Equatable, Sendable { var trouble: DockerTrouble }

/// Opens whichever program provides Docker on this Mac.
struct DockerStarter: Sendable {
    struct Provider: Equatable, Sendable {
        var bundleID: String
        /// What its socket's path contains.
        var socket: String
    }

    static let providers = [
        Provider(bundleID: "com.docker.docker", socket: "/.docker/"),
        Provider(bundleID: "dev.kdrag0n.MacVirt", socket: "/.orbstack/"),
        Provider(bundleID: "io.rancherdesktop.app", socket: "/.rd/"),
        Provider(bundleID: "io.podman_desktop.PodmanDesktop", socket: "/podman/")
    ]

    var runner: any BinaryRunner = ProcessBinaryRunner()
    var runtime: @Sendable () -> DockerRuntimeResolution? = { DockerRuntimeResolver.resolve() }
    var isInstalled: @MainActor @Sendable (Provider) -> Bool = {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0.bundleID) != nil
    }
    var open: @MainActor @Sendable (Provider) async -> Bool = { provider in
        guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: provider.bundleID) else { return false }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = false
        return (try? await NSWorkspace.shared.openApplication(at: app, configuration: configuration)) != nil
    }

    /// False when nothing here knows how to start it.
    @MainActor
    func start() async -> Bool {
        var endpoint = ""
        if let docker = runtime(), case .local(let context) = await DockerContextProbe.resolve(runner: runner, dockerRuntime: docker) {
            endpoint = context.localEndpoint ?? ""
        }
        if endpoint.contains("/.colima/") { return await startColima(endpoint) }
        // The one the command talks to first; starting another would not help.
        if let provider = Self.providers.first(where: { endpoint.contains($0.socket) }), isInstalled(provider) {
            return await open(provider)
        }
        // A shared link such as /var/run/docker.sock names none of them.
        guard let provider = Self.providers.first(where: isInstalled) else { return false }
        return await open(provider)
    }

    private func startColima(_ endpoint: String) async -> Bool {
        let colima = RuntimePathResolver.detectExecutablePath(named: "colima")
        guard !colima.isEmpty else { return false }
        // The folder that holds the socket is the profile's name.
        let profile = URL(fileURLWithPath: String(endpoint.dropFirst("unix://".count))).deletingLastPathComponent().lastPathComponent
        let result = await runner.run(
            path: colima, args: ["start"] + (profile == ".colima" ? [] : [profile]), timeout: 300,
            environment: RuntimeProcessEnvironment.enriched()
        )
        return result.isSuccess
    }
}
