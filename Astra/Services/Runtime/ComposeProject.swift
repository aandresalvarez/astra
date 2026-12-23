import Foundation
import ASTRACore

/// One service of a Compose project, as `docker compose config` printed it.
/// Only what ASTRA applies or reports is kept.
struct ComposeService: Equatable, Sendable {
    struct Build: Equatable, Sendable {
        /// Absolute, as Compose resolved it.
        var context: String
        /// Relative to the context unless it starts with `/`.
        var dockerfile: String
        var target: String?
        var arguments: [String: String]
        var hasInlineDockerfile = false
        /// Build settings ASTRA does not pass on.
        var otherOptions: [String] = []
    }

    struct Mount: Equatable, Sendable {
        var type: String
        var source: String
        var target: String
    }

    struct Dependency: Equatable, Sendable {
        var name: String
        var waitsUntilHealthy: Bool
    }

    var name: String
    var image: String?
    var build: Build?
    var environment: [String: String] = [:]
    /// Variables the file passes through by name and nothing Compose was
    /// shown gives a value to. Compose prints no warning about these.
    var unsetVariables: [String] = []
    var mounts: [Mount] = []
    var dependencies: [Dependency] = []
    /// `env_file` paths, absolute.
    var variableFiles: [String] = []
    var command: [String]?
    var entrypoint: [String]?
    var user: String?
    var workingDirectory: String?
    var healthCheck: ExecutionEnvironmentCompanionService.HealthCheck?
    var usesInit = false
    var networkMode: String?
    var publishedPorts: [String] = []
    var secrets: [String] = []
    /// What would let the container act outside itself on this Mac. A service
    /// that asks for any of it is not started.
    var boundaryRequests: [String] = []
    /// Settings ASTRA neither applies nor knows to be harmless to drop.
    var otherSettings: [String] = []
}

/// A Compose project after Compose itself applied interpolation, profiles,
/// includes and `extends`. ASTRA reads the result and never the YAML.
struct ComposeProject: Equatable, Sendable {
    var services: [String: ComposeService]
    /// Variables the file takes from the environment that Compose found
    /// unset, and filled with nothing. ASTRA shows Compose only a few of this
    /// Mac's variables, so a token the file asks for is among these.
    var unsetVariables: [String] = []
    /// Whether the services' variable files were opened.
    var readVariableFiles = false

    init(services: [ComposeService]) {
        self.services = Dictionary(services.map { ($0.name, $0) }) { first, _ in first }
    }

    /// `nil` when the text is not what `docker compose config --format json` prints.
    init?(json: Data) {
        guard let root = (try? JSONSerialization.jsonObject(with: json)) as? [String: Any],
              let services = root["services"] as? [String: Any] else { return nil }
        self.init(services: services.compactMap { name, value in
            (value as? [String: Any]).map { ComposeService(name: name, json: $0) }
        })
    }

    /// Whether a second reading, with the services' variable files, is
    /// allowed and would add anything. Compose opens every service's files
    /// or none, so one file outside the folder keeps them all closed.
    func usesVariableFiles(inside folder: String) -> Bool {
        let files = services.values.flatMap(\.variableFiles)
        return !files.isEmpty && files.allSatisfy { ContainerDefinitionResolver.isInside($0, folder) }
    }

    /// The same project with the variables of `resolved`, which was read with
    /// the variable files, for each service whose files are all in the folder.
    func takingVariables(from resolved: ComposeProject, inside folder: String) -> ComposeProject {
        var project = self
        project.readVariableFiles = true
        for (name, service) in services where service.readsVariableFiles(inside: folder) {
            guard let read = resolved.services[name] else { continue }
            project.services[name]?.environment = read.environment
            project.services[name]?.unsetVariables = read.unsetVariables
        }
        // A variable file can ask for a name the Compose file does not.
        project.unsetVariables += resolved.unsetVariables.filter { !unsetVariables.contains($0) }
        return project
    }
}

extension ComposeService {
    /// A file outside the workspace folder is one of this Mac's own, and its
    /// lines would become variables in a container. Links are followed, as
    /// Compose follows them.
    func readsVariableFiles(inside folder: String) -> Bool {
        !variableFiles.isEmpty && variableFiles.allSatisfy { ContainerDefinitionResolver.isInside($0, folder) }
    }

    /// Settings ASTRA reads, and ones that mean nothing for a container it
    /// starts itself. Any other is reported.
    private static let knownSettings: Set<String> = [
        "image", "build", "environment", "volumes", "depends_on", "env_file", "command", "entrypoint", "user",
        "working_dir", "healthcheck", "init", "network_mode", "ports", "secrets", "configs",
        "privileged", "cap_add", "security_opt", "pid", "ipc", "userns_mode", "uts", "cgroup", "devices",
        "device_cgroup_rules",
        "networks", "restart", "container_name", "hostname", "labels", "profiles", "stdin_open", "tty",
        "pull_policy", "logging", "develop", "scale", "stop_grace_period", "stop_signal", "attach",
        "annotations", "expose", "cap_drop"
    ]
    private static let namespaces = ["pid", "ipc", "userns_mode", "uts", "cgroup"]

    init(name: String, json: [String: Any]) {
        self.name = name
        image = Self.text(json["image"])
        if let build = json["build"] as? [String: Any] {
            var arguments: [String: String] = [:]
            for (key, value) in build["args"] as? [String: Any] ?? [:] { arguments[key] = Self.text(value) }
            let read: Set<String> = ["context", "dockerfile", "target", "args", "dockerfile_inline"]
            self.build = Build(
                context: Self.text(build["context"]) ?? "",
                dockerfile: Self.text(build["dockerfile"]) ?? "Dockerfile",
                target: Self.text(build["target"]),
                arguments: arguments,
                hasInlineDockerfile: Self.text(build["dockerfile_inline"]) != nil,
                otherOptions: build.keys.filter { !read.contains($0) }.sorted()
            )
        }
        for (key, value) in json["environment"] as? [String: Any] ?? [:] {
            if let text = Self.text(value) { environment[key] = text } else { unsetVariables.append(key) }
        }
        unsetVariables.sort()
        for mount in json["volumes"] as? [[String: Any]] ?? [] {
            mounts.append(Mount(
                type: Self.text(mount["type"]) ?? "volume",
                source: Self.text(mount["source"]) ?? "",
                target: Self.text(mount["target"]) ?? ""
            ))
        }
        for (dependency, value) in (json["depends_on"] as? [String: Any] ?? [:]).sorted(by: { $0.key < $1.key }) {
            let condition = Self.text((value as? [String: Any])?["condition"])
            dependencies.append(Dependency(name: dependency, waitsUntilHealthy: condition == "service_healthy"))
        }
        variableFiles = (json["env_file"] as? [[String: Any]] ?? []).compactMap { Self.text($0["path"]) }
        command = json["command"] as? [String]
        entrypoint = json["entrypoint"] as? [String]
        user = Self.text(json["user"])
        workingDirectory = Self.text(json["working_dir"])
        usesInit = json["init"] as? Bool == true
        networkMode = Self.text(json["network_mode"])
        healthCheck = Self.healthCheck(json["healthcheck"] as? [String: Any])
        for port in json["ports"] as? [[String: Any]] ?? [] {
            let target = Self.text(port["target"]) ?? ""
            publishedPorts.append(Self.text(port["published"]).map { "\($0):\(target)" } ?? target)
        }
        for key in ["secrets", "configs"] {
            secrets += (json[key] as? [[String: Any]] ?? []).compactMap { Self.text($0["source"]) }
        }
        var other = json.keys.filter { !Self.knownSettings.contains($0) }
        // Sharing another container's namespace is not this Mac's, so it is
        // not refused; it is not given either, and is said.
        other += Self.namespaces.filter { key in Self.text(json[key]).map { $0 != "host" && !$0.isEmpty } ?? false }
        let named = (json["networks"] as? [String: Any] ?? [:]).values.contains {
            (($0 as? [String: Any])?["aliases"] as? [Any])?.isEmpty == false
        }
        // Timing for the image's own check, with no command of the file's: not passed on.
        if let check = json["healthcheck"] as? [String: Any], !check.isEmpty, (check["test"] as? [Any]) == nil,
           check["disable"] as? Bool != true { other.append("healthcheck timing") }
        // `docker create` has no way to say "no command" beside an image's own entry point.
        if (json["command"] as? [Any])?.isEmpty == true, (json["entrypoint"] as? [Any]) == nil { other.append("command: []") }
        otherSettings = (other + (named ? ["network aliases"] : [])).sorted()
        boundaryRequests = Self.boundaryRequests(json, mounts: mounts)
    }

    private static func boundaryRequests(_ json: [String: Any], mounts: [Mount]) -> [String] {
        var requests: [String] = []
        if json["privileged"] as? Bool == true { requests.append("privileged mode") }
        if let added = json["cap_add"] as? [Any], !added.isEmpty { requests.append("added capabilities") }
        // The one option that only takes away is not a request for more.
        let options = (json["security_opt"] as? [Any] ?? []).filter {
            !["no-new-privileges", "no-new-privileges:true", "no-new-privileges=true"].contains($0 as? String ?? "")
        }
        if !options.isEmpty { requests.append("security options") }
        if text(json["network_mode"]) == "host" { requests.append("host networking") }
        if namespaces.contains(where: { text(json[$0]) == "host" }) {
            requests.append("this Mac's own process namespaces")
        }
        if ["devices", "device_cgroup_rules"].contains(where: { (json[$0] as? [Any])?.isEmpty == false }) {
            requests.append("devices")
        }
        if mounts.contains(where: { $0.type == "bind" && isDockerSocket($0) }) { requests.append("the Docker socket") }
        return requests
    }

    static func isDockerSocket(_ mount: Mount) -> Bool {
        DockerExecutionPlanner.isDockerSocketMount(rawPath: mount.source) || mount.target.hasSuffix("docker.sock")
    }

    /// Docker's command line takes a health check as a shell line, so the
    /// form without a shell is quoted into one.
    private static func healthCheck(_ json: [String: Any]?) -> ExecutionEnvironmentCompanionService.HealthCheck? {
        guard let json else { return nil }
        // Turned off in the file: the image's own check is turned off too.
        if json["disable"] as? Bool == true || (json["test"] as? [String]) == ["NONE"] { return .init(command: "") }
        guard let test = json["test"] as? [String], test.count > 1 else { return nil }
        let command: String
        switch test[0] {
        case "CMD-SHELL": command = test[1]
        case "CMD": command = test.dropFirst().map(shellQuoted).joined(separator: " ")
        default: return nil
        }
        return .init(
            command: command,
            interval: seconds(json["interval"]), timeout: seconds(json["timeout"]),
            retries: (json["retries"] as? NSNumber)?.intValue, startPeriod: seconds(json["start_period"])
        )
    }

    private static func shellQuoted(_ word: String) -> String {
        "'" + word.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// A Go duration such as `1m30s`, in whole seconds and at least one.
    static func seconds(_ value: Any?) -> Int? {
        guard let written = text(value), !written.isEmpty else { return nil }
        let units: [(String, Double)] = [("ms", 0.001), ("us", 0.000_001), ("µs", 0.000_001), ("ns", 0.000_000_001), ("h", 3_600), ("m", 60), ("s", 1)]
        var rest = written[...]
        var total = 0.0
        while !rest.isEmpty {
            let number = rest.prefix { $0.isNumber || $0 == "." }
            rest = rest.dropFirst(number.count)
            guard let amount = Double(number), let unit = units.first(where: { rest.hasPrefix($0.0) }) else { return nil }
            total += amount * unit.1
            rest = rest.dropFirst(unit.0.count)
        }
        return max(1, Int(total.rounded(.up)))
    }

    private static func text(_ value: Any?) -> String? {
        if let text = value as? String { return text }
        guard let number = value as? NSNumber else { return nil }
        return CFGetTypeID(number) == CFBooleanGetTypeID() ? (number.boolValue ? "true" : "false") : number.stringValue
    }
}

/// Why a Compose project could not be read.
enum ComposeReadFailure: Error, Equatable, Sendable {
    case dockerMissing
    case pluginMissing
    /// The project names a file outside the workspace folder.
    case outsideFolder(String)
    /// Compose's own words, for example about a mistake in the file.
    case invalid(String)

    var issue: String {
        switch self {
        case .dockerMissing:
            return "ASTRA reads Compose files with Docker, which was not found on this Mac. Install Docker, then refresh."
        case .pluginMissing:
            return "ASTRA reads Compose files with Docker's Compose plugin, which this Mac's Docker does not have. "
                + "Install Docker Compose, then refresh."
        case .outsideFolder(let detail):
            return "The project's Compose file reads a file outside this workspace folder, which ASTRA does not allow. \(detail)"
        case .invalid(let detail):
            return "Docker Compose could not read the project's Compose file. \(detail.isEmpty ? "It gave no reason." : detail)"
        }
    }
}

protocol ComposeProjectReading: Sendable {
    /// The project these files define. `folder` is the workspace folder: a
    /// service's variable files are read only when they are inside it.
    func project(files: [String], folder: String) async -> Result<ComposeProject, ComposeReadFailure>
}

/// Asks Docker's Compose plugin what a project's files mean. Compose only
/// reads: it starts nothing, and the daemon is not asked.
struct ComposeProjectReader: ComposeProjectReading {
    static let timeout: TimeInterval = 30

    var runner: any BinaryRunner = ProcessBinaryRunner()
    var runtime: @Sendable () -> DockerRuntimeResolution? = { DockerRuntimeResolver.resolve() }

    /// The first reading leaves the services' variable files alone, so that
    /// ASTRA sees where they are before any is opened.
    static func arguments(files: [String], readsVariableFiles: Bool) -> [String] {
        ["compose"] + files.flatMap { ["-f", $0] } + ["config", "--format", "json"]
            + (readsVariableFiles ? [] : ["--no-env-resolution"])
    }

    /// A file may name a part of itself that lives in a Git repository or a
    /// registry. Reading a project must not download or run anything.
    static let environment = ["COMPOSE_EXPERIMENTAL_GIT_REMOTE": "false", "COMPOSE_EXPERIMENTAL_OCI_REMOTE": "false"]

    /// What Docker needs to find itself and its plugin.
    static let dockerNames: Set<String> = ["PATH", "DOCKER_HOST", "DOCKER_CONTEXT", "DOCKER_CONFIG"]

    /// Compose fills `${NAME}` in a file from the environment it runs in, and
    /// what it fills in becomes a variable in a container. So it is shown the
    /// names a dev container file may copy from this Mac and no others: a
    /// project file must not be able to take the person's tokens.
    static func environment(from docker: [String: String]) -> [String: String] {
        let kept = DevContainerVariables.copiedHostNames.union(dockerNames)
        return docker.filter { kept.contains($0.key) }.merging(environment) { _, ours in ours }
    }

    /// The names in Compose's warnings about variables that are not set.
    static func unsetVariables(in warnings: String) -> [String] {
        guard let pattern = try? NSRegularExpression(pattern: #"The \\?"([A-Za-z_][A-Za-z0-9_]*)\\?" variable is not set"#) else { return [] }
        var names: [String] = []
        for match in pattern.matches(in: warnings, range: NSRange(warnings.startIndex..., in: warnings)) {
            guard let range = Range(match.range(at: 1), in: warnings) else { continue }
            if !names.contains(String(warnings[range])) { names.append(String(warnings[range])) }
        }
        return names
    }

    func project(files: [String], folder: String) async -> Result<ComposeProject, ComposeReadFailure> {
        guard let docker = runtime() else { return .failure(.dockerMissing) }
        let environment = Self.environment(from: docker.environment)
        func read(_ readsVariableFiles: Bool) async -> Result<ComposeProject, ComposeReadFailure> {
            let command = ComposeReaderSandbox.command(
                docker: docker.executablePath, arguments: Self.arguments(files: files, readsVariableFiles: readsVariableFiles),
                folder: folder, environment: environment
            )
            let result = await runner.run(path: command.path, args: command.arguments, timeout: Self.timeout, environment: environment)
            guard result.isSuccess else { return .failure(Self.failure(result)) }
            guard var project = ComposeProject(json: Data(result.stdout.utf8)) else {
                return .failure(.invalid("Its answer was not the project."))
            }
            project.unsetVariables = Self.unsetVariables(in: result.stderr)
            return .success(project)
        }
        let first = await read(false)
        guard case .success(let project) = first else { return first }
        guard project.usesVariableFiles(inside: folder) else { return .success(project) }
        // A variable file that is missing or cannot be read is the project's
        // mistake, and Compose's words say which.
        return await read(true).map { project.takingVariables(from: $0, inside: folder) }
    }

    static func failure(_ result: RunResult) -> ComposeReadFailure {
        if case .launchFailed = result.outcome { return .dockerMissing }
        if result.timedOut { return .invalid("It did not answer in time.") }
        let text = result.stderr.isEmpty ? result.stdout : result.stderr
        let lower = text.lowercased()
        // Docker without the plugin takes `compose` for a command of its own
        // that it does not have, or reads `-f` as one of its own options.
        if lower.contains("is not a docker command") || lower.contains("unknown command: docker compose")
            || lower.contains("unknown shorthand flag") {
            return .pluginMissing
        }
        let words = DockerImagePreparationService.lastLine(text)
        if lower.contains("sandbox-exec: execvp") { return .dockerMissing }
        // What macOS answers when `ComposeReaderSandbox` holds a file back.
        return lower.contains("operation not permitted") ? .outsideFolder(words) : .invalid(words)
    }
}
