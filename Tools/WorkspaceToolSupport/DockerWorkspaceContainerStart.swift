import Foundation

/// How the long-lived container that workspace commands run in is made.
///
/// The app makes it (`WorkspaceContainerService`) and the workspace tool only
/// runs commands in it. The container must come up the same way for any image,
/// so nothing here depends on what the image was built to do:
/// - the entry point is replaced, because an image whose entry point is an
///   application would otherwise receive the keep-alive script as arguments;
/// - `--init` puts a small process at PID 1 that forwards signals and reaps
///   finished children, so `docker stop` ends the container at once. It also
///   means Docker reports a start before the shell is known to exist, so the
///   app checks for one (`shellProbeArguments`) before it makes a container;
/// - the image's own `PATH` is kept, with ASTRA's project directories in front
///   of it, so tools the image installs outside the standard directories
///   (`/usr/local/go/bin`, `/opt/conda/bin`, ...) are still found.
public enum DockerWorkspaceContainerStart {
    /// An image without `sleep` waits on its standard input instead, which
    /// `-i` keeps open and nobody writes to. `read` is part of every `sh`.
    /// `exit` keeps the loop from spinning should that ever end.
    public static let keepAliveScript = "while :; do sleep 3600 || read -r _ || exit 1; done"

    static let systemDirectories = [
        "/usr/local/sbin", "/usr/local/bin", "/usr/sbin", "/usr/bin", "/sbin", "/bin"
    ]

    /// A Docker volume and where it goes in the container.
    public struct Volume: Equatable, Hashable, Sendable {
        public var name: String
        public var containerPath: String

        public init(name: String, containerPath: String) {
            self.name = name
            self.containerPath = containerPath
        }
    }

    /// The names of `names` that a container can be made without. Each is
    /// given to Docker with no value, which takes away the image's own as long
    /// as Docker's client has none either, so the caller removes them there.
    /// A name the client reads itself is not among them: without
    /// `DOCKER_HOST` it would make the container in another Docker than the
    /// one the launch checked. Such a name is not given to Docker at all, so
    /// the client keeps its value and the container never gets it.
    public static func removableVariables(_ names: [String]) -> [String] {
        Set(names).filter {
            $0.range(of: #"^[A-Za-z_][A-Za-z0-9_]*\z"#, options: .regularExpression) != nil && !steersDockerClient($0)
        }.sorted()
    }

    /// Where Docker is and how to reach it: its own settings, TLS and API
    /// version among them, its folders and helpers, an SSH agent. Not a proxy:
    /// Docker is on this Mac, and its client adds the proxies of its settings
    /// file to a container that is not told to be without them.
    private static func steersDockerClient(_ name: String) -> Bool {
        let name = name.uppercased()
        return ["PATH", "HOME", "TMPDIR", "SSH_AUTH_SOCK"].contains(name) || name.hasPrefix("DOCKER_")
    }

    /// `docker create` arguments. The variables in `containerEnvironment` are
    /// named only, so the caller gives Docker's client their values.
    public static func createArguments(
        configuration: WorkspaceToolConfiguration,
        imagePATH: String?,
        user: String? = nil,
        volumes: [Volume] = [],
        labels: [String: String] = [:],
        networkAliases: [String] = []
    ) -> [String] {
        var args = ["create", "-i", "--name", configuration.containerName]
        for key in labels.keys.sorted() {
            args += ["--label", "\(key)=\(labels[key] ?? "")"]
        }
        args += ["--workdir", configuration.workdir, "--network", configuration.network]
        // The names other containers on the same network know this one by.
        for alias in networkAliases { args += ["--network-alias", alias] }
        if let user { args += ["--user", user] }
        for mount in configuration.mounts {
            args += ["--volume", "\(mount.hostPath):\(mount.containerPath):\(mount.access)"]
        }
        for volume in volumes {
            args += ["--volume", "\(volume.name):\(volume.containerPath)"]
        }
        // What ASTRA sets wins, so a project cannot point the credential
        // variables somewhere else.
        let project = configuration.projectEnvironment.filter {
            $0.key != "PATH" && configuration.containerEnvironment[$0.key] == nil
        }
        for key in project.keys.sorted() {
            args += ["--env", "\(key)=\(project[key] ?? "")"]
        }
        // See `removableVariables`.
        for key in configuration.unsetProjectEnvironment where configuration.containerEnvironment[key] == nil && project[key] == nil {
            args += ["--env", key]
        }
        for key in configuration.containerEnvironment.keys.sorted() {
            if key == "PATH", let value = configuration.containerEnvironment[key] {
                let path = configuration.usesDefaultContainerPATH
                    ? mergedPATH(
                        astraPATH: (toolDirectories(in: volumes) + [value]).joined(separator: ":"),
                        imagePATH: configuration.projectEnvironment["PATH"] ?? imagePATH
                    )
                    : value
                args += ["--env", "\(key)=\(path)"]
            } else {
                args += ["--env", key]
            }
        }
        args += ["--init", "--entrypoint", "sh", configuration.image, "-c", keepAliveScript]
        return args
    }

    /// Where the packages a project installs into a volume put their commands.
    private static func toolDirectories(in volumes: [Volume]) -> [String] {
        volumes.compactMap { volume in
            switch (volume.containerPath as NSString).lastPathComponent {
            case ".venv", "venv": volume.containerPath + "/bin"
            case "node_modules": volume.containerPath + "/.bin"
            default: nil
            }
        }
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
    public static func failureMessage(stderr: String, image: String) -> String? {
        let lower = stderr.lowercased()
        let namesShell = lower.contains("exec: \"sh\"") || lower.contains("exec: \\\"sh\\\"")
            || lower.contains("exec: sh:")
            || lower.contains("executable file `sh` not found") // crun, which Podman uses
        let notFound = lower.contains("executable file") || lower.contains("no such file or directory")
        guard namesShell, notFound else { return nil }
        return "The image \(image) has no shell (sh). ASTRA runs project commands through a shell, "
            + "so this image cannot be a workspace container. Choose an image that includes one."
    }

    /// Can the image run `sh` as this user? No mounts, no network, no
    /// download, and never the image's own program.
    public static func shellProbeArguments(image: String, user: String? = nil) -> [String] {
        ["run", "--rm", "--pull", "never", "--network", "none"]
            + (user.map { ["--user", $0] } ?? [])
            + ["--entrypoint", "sh", image, "-c", "exit 0"]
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
            return stdout.split(whereSeparator: \.isWhitespace).first == "false"
        }
        let lower = stderr.lowercased()
        return lower.contains("no such object") || lower.contains("no such container")
    }

    /// When the container that `docker inspect` describes was last started. It
    /// stays the same for as long as what runs in the container can.
    static func startTime(exitCode: Int32, stdout: String) -> String? {
        let fields = stdout.split(whereSeparator: \.isWhitespace)
        return exitCode == 0 && fields.count == 2 ? String(fields[1]) : nil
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
    /// tool does not start it: ASTRA does, with the next message of the task.
    static let containerGoneMessage = "The workspace container is not running, so the command did not run. "
        + "ASTRA starts it again with the next message in this task. Tell the user the container stopped."

    private static func components(_ path: String) -> [String] {
        path.split(separator: ":").map(String.init)
            .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
    }
}
