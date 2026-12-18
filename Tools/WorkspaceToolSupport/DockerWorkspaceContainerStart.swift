import Foundation

/// How ASTRA starts the long-lived container that workspace commands run in.
///
/// The container must come up the same way for any image, so nothing here
/// depends on what the image was built to do:
/// - the entry point is replaced, because an image whose entry point is an
///   application would otherwise receive the keep-alive script as arguments;
/// - `--init` puts a small process at PID 1 that forwards signals and reaps
///   finished children, so `docker stop` ends the container at once. It also
///   means `docker run -d` succeeds before the shell is known to exist, so a
///   missing shell first shows as a command that finds no container: see
///   `containerGoneMessage`;
/// - the image's own `PATH` is kept, with ASTRA's project directories in front
///   of it, so tools the image installs outside the standard directories
///   (`/usr/local/go/bin`, `/opt/conda/bin`, ...) are still found.
enum DockerWorkspaceContainerStart {
    /// An image without `sleep` waits on its standard input instead, which
    /// `-i` keeps open and nobody writes to. `read` is part of every `sh`.
    /// `exit` keeps the loop from spinning should that ever end.
    static let keepAliveScript = "while :; do sleep 3600 || read -r _ || exit 1; done"

    static let systemDirectories = [
        "/usr/local/sbin", "/usr/local/bin", "/usr/sbin", "/usr/bin", "/sbin", "/bin"
    ]

    static let imageEnvironmentArguments = ["image", "inspect", "--format", "{{range .Config.Env}}{{println .}}{{end}}"]

    static func arguments(configuration: WorkspaceToolConfiguration, imagePATH: String?) -> [String] {
        var args = [
            "run", "--rm", "-d", "-i",
            "--name", configuration.containerName,
            "--label", "com.coral.astra.workspace_executor=true",
            "--label", "com.coral.astra.task=\(configuration.taskID)",
            "--label", "com.coral.astra.run=\(configuration.runID)",
            "--workdir", configuration.workdir,
            "--network", configuration.network
        ]
        for mount in configuration.mounts {
            args += ["--volume", "\(mount.hostPath):\(mount.containerPath):\(mount.access)"]
        }
        // What ASTRA sets wins, so a project cannot point the credential
        // variables somewhere else.
        let project = configuration.projectEnvironment.filter {
            $0.key != "PATH" && configuration.containerEnvironment[$0.key] == nil
        }
        for key in project.keys.sorted() {
            args += ["--env", "\(key)=\(project[key] ?? "")"]
        }
        for key in configuration.containerEnvironment.keys.sorted() {
            if key == "PATH", let value = configuration.containerEnvironment[key] {
                let path = configuration.usesDefaultContainerPATH
                    ? mergedPATH(astraPATH: value, imagePATH: configuration.projectEnvironment["PATH"] ?? imagePATH)
                    : value
                args += ["--env", "\(key)=\(path)"]
            } else {
                args += ["--env", key]
            }
        }
        args += ["--init", "--entrypoint", "sh", configuration.image, "-c", keepAliveScript]
        return args
    }

    /// The `PATH` value among the `KEY=value` lines `docker image inspect` prints.
    static func imagePATH(fromEnvironmentLines output: String) -> String? {
        for line in output.split(whereSeparator: \.isNewline) where line.hasPrefix("PATH=") {
            let value = line.dropFirst("PATH=".count).trimmingCharacters(in: .whitespaces)
            return value.isEmpty ? nil : value
        }
        return nil
    }

    /// ASTRA's project directories first, then everything the image declares,
    /// then the standard directories ASTRA always wants reachable.
    static func mergedPATH(astraPATH: String, imagePATH: String?) -> String {
        let image = components(imagePATH ?? "")
        guard !image.isEmpty else { return astraPATH }
        let astra = components(astraPATH)
        let project = astra.filter { !systemDirectories.contains($0) }
        let system = astra.filter { systemDirectories.contains($0) }
        var seen: Set<String> = []
        return (project + image + system)
            .filter { seen.insert($0).inserted }
            .joined(separator: ":")
    }

    /// Docker's own text when the image has no `sh` names the container
    /// runtime, not the cause. Say what is wrong and what to do about it.
    static func failureMessage(stderr: String, image: String) -> String? {
        let lower = stderr.lowercased()
        let namesShell = lower.contains("exec: \"sh\"") || lower.contains("exec: \\\"sh\\\"")
            || lower.contains("exec: sh:")
            || lower.contains("executable file `sh` not found") // crun, which Podman uses
        let notFound = lower.contains("executable file") || lower.contains("no such file or directory")
        guard namesShell, notFound else { return nil }
        return "The image \(image) has no shell (sh). ASTRA runs project commands through a shell, "
            + "so this image cannot be a workspace container. Choose an image that includes one."
    }

    /// The same check ASTRA runs when a person names an image: can it run `sh`?
    /// No mounts, no network, no download, and never the image's own program.
    static func shellProbeArguments(image: String) -> [String] {
        ["run", "--rm", "--pull", "never", "--network", "none", "--entrypoint", "sh", image, "-c", "exit 0"]
    }

    /// Docker's words for "there is no such running container to run that in".
    /// A cheap first filter only: a command inside the container can print the
    /// same words, so the caller confirms with Docker before believing it.
    static func reportsContainerGone(_ stderr: String) -> Bool {
        let lower = stderr.lowercased()
        return lower.contains("no such container") || lower.contains("is not running")
    }

    /// `docker inspect` of the container, read as a yes only when Docker says so.
    static func confirmsContainerGone(exitCode: Int32, stdout: String, stderr: String) -> Bool {
        if exitCode == 0 {
            return stdout.trimmingCharacters(in: .whitespacesAndNewlines) == "false"
        }
        let lower = stderr.lowercased()
        return lower.contains("no such object") || lower.contains("no such container")
    }

    /// `docker exec` can reach a shell-less container before its init process
    /// has given up. A cheap first filter only: a command can print the same
    /// refusal, so the caller confirms with `shellProbeArguments`.
    static func reportsRefusedShell(_ stderr: String) -> Bool {
        stderr.lowercased().contains("oci runtime") && failureMessage(stderr: stderr, image: "") != nil
    }

    /// The Docker the tool may talk to: the endpoint ASTRA checked, or an
    /// inherited one, and only ever a socket on this Mac. Anything else could
    /// send the project's folders and credentials to another machine.
    static func localEndpoint(in environment: [String: String]) -> String? {
        [environment["ASTRA_WORKSPACE_DOCKER_HOST"], environment["DOCKER_HOST"]]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { $0.lowercased().hasPrefix("unix://") || $0.lowercased().hasPrefix("npipe://") }
    }

    /// What to tell the agent when a command found the container gone. The
    /// probe separates an image that can never work from a container that died.
    static func containerGoneMessage(probeStderr: String, probeSucceeded: Bool, image: String) -> String {
        if !probeSucceeded, let noShell = failureMessage(stderr: probeStderr, image: image) {
            return noShell
        }
        let detail = probeSucceeded ? "" : firstErrorLine(probeStderr).map { " Docker said: \($0)" } ?? ""
        return "The workspace container is not running, so the command did not run. "
            + "ASTRA starts a new container on the next command.\(detail)"
    }

    private static func firstErrorLine(_ text: String) -> String? {
        text.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty }
    }

    private static func components(_ path: String) -> [String] {
        path.split(separator: ":").map(String.init)
            .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
    }
}
