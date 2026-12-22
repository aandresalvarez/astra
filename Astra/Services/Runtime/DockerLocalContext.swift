import Foundation
import ASTRACore

/// The Docker connection the CLI uses right now.
///
/// ASTRA runs workspace containers only on a Docker that lives on this Mac: it
/// mounts local folders, and a daemon on another machine would not see them.
/// Which product provides that Docker does not matter. Docker Desktop, Colima,
/// OrbStack, Rancher Desktop and Podman each name their context differently,
/// so the decision reads the endpoint the CLI resolves, after `DOCKER_HOST`
/// and `DOCKER_CONTEXT`, and never the context's name.
struct DockerContextSnapshot: Equatable, Sendable {
    var name: String
    /// `nil` when the CLI reported a name only.
    var endpoint: String?

    /// The endpoint, when it is a socket on this Mac. The workspace tool is
    /// handed this value so it reaches the daemon ASTRA checked, whatever the
    /// default socket path points at.
    var localEndpoint: String? {
        guard let endpoint, DockerContextProbe.isLocalEndpoint(endpoint) else { return nil }
        return endpoint
    }

    /// The CLI for the commands that follow this check. Someone can switch
    /// contexts between two of them, so they name the daemon that was checked
    /// instead of whichever is current by then.
    func pinning(_ runtime: DockerRuntimeResolution) -> DockerRuntimeResolution {
        guard let localEndpoint else { return runtime }
        return DockerRuntimeResolution(
            executablePath: runtime.executablePath,
            environment: runtime.environment.merging(["DOCKER_HOST": localEndpoint, "DOCKER_CONTEXT": ""]) { $1 }
        )
    }
}

enum DockerContextProbeOutcome: Equatable, Sendable {
    case local(DockerContextSnapshot)
    case remote(String)
    /// The CLI could not answer. Each caller maps the result with its own
    /// error vocabulary.
    case failed(RunResult)
}

enum DockerContextProbe {
    /// With no name, `docker context inspect` describes the context in use and
    /// reports the endpoint with `DOCKER_HOST` already applied.
    static let arguments = ["context", "inspect", "--format", "{{.Name}}\t{{.Endpoints.docker.Host}}"]
    static let timeout: TimeInterval = 3

    static func parse(_ output: String) -> DockerContextSnapshot {
        let line = output
            .split(whereSeparator: \.isNewline)
            .map { String($0) }
            .first { !$0.trimmingCharacters(in: .whitespaces).isEmpty } ?? ""
        let fields = line.split(separator: "\t", omittingEmptySubsequences: false).map {
            $0.trimmingCharacters(in: .whitespaces)
        }
        let endpoint = fields.count > 1 ? fields[1] : ""
        return DockerContextSnapshot(
            name: fields.first ?? "",
            endpoint: endpoint.isEmpty || endpoint == "<no value>" ? nil : endpoint
        )
    }

    /// A Unix socket (or a Windows named pipe) is served by a daemon on this
    /// machine. `tcp://`, `ssh://` and anything else may be another machine.
    static func isLocalEndpoint(_ endpoint: String) -> Bool {
        let lower = endpoint.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return lower.hasPrefix("unix://") || lower.hasPrefix("npipe://")
    }

    /// The socket itself, when the endpoint is a link to it. Runtimes share
    /// links such as `/var/run/docker.sock`, and one can be repointed while a
    /// run is going. The run would then ask another daemon about its container
    /// and read "no such container" as proof that it ended.
    static func pinnedEndpoint(_ endpoint: String) -> String {
        let scheme = "unix://"
        guard endpoint.lowercased().hasPrefix(scheme),
              let resolved = realpath(String(endpoint.dropFirst(scheme.count)), nil) else { return endpoint }
        defer { free(resolved) }
        return scheme + String(cString: resolved)
    }

    /// The socket of the Docker in use now, or nil when none on this Mac answers.
    static func currentLocalEndpoint() async -> String? {
        guard let docker = DockerRuntimeResolver.resolve(),
              case .local(let context) = await resolve(runner: ProcessBinaryRunner(), dockerRuntime: docker) else { return nil }
        return context.localEndpoint
    }

    static func resolve(
        runner: any BinaryRunner,
        dockerRuntime: DockerRuntimeResolution
    ) async -> DockerContextProbeOutcome {
        let result = await runner.run(
            path: dockerRuntime.executablePath,
            args: arguments,
            timeout: timeout,
            environment: dockerRuntime.environment
        )
        guard result.isSuccess else { return .failed(result) }
        var snapshot = parse(result.stdout)
        snapshot.endpoint = snapshot.endpoint.map(pinnedEndpoint)
        let readiness = DockerReadinessService.evaluate(
            dockerStatus: .healthy(path: "docker", version: ""),
            dockerContext: snapshot.name,
            dockerHost: dockerRuntime.environment["DOCKER_HOST"],
            dockerEndpoint: snapshot.endpoint
        )
        guard readiness.state != .unsafeRemoteContext else {
            return .remote(readiness.issue ?? "Docker is using a remote context.")
        }
        return .local(snapshot)
    }
}
