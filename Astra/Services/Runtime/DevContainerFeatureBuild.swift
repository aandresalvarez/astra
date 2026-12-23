import Foundation
import ASTRACore

/// The dev container build tool (`devcontainer`, from `@devcontainers/cli`).
/// ASTRA uses it for one thing: to build an image that has a definition's
/// features in it. ASTRA never downloads or installs the tool.
enum DevContainerBuildTool {
    static let name = "devcontainer"
    static let installCommand = "npm install -g @devcontainers/cli"

    /// Where people's installs put it. Looked at before `PATH`, as for Docker,
    /// so an app opened from the Dock finds what a terminal finds.
    static var directories: [String] {
        [
            RuntimePathResolver.userLocalBin, RuntimePathResolver.homebrewBin, RuntimePathResolver.usrLocalBin,
            RuntimePathResolver.npmGlobalBin, "\(NSHomeDirectory())/.devcontainers/bin"
        ]
    }

    /// The tool's path, or nil when it is not installed. A copy inside
    /// `folder`, the workspace folder, does not count: the project must not be
    /// able to supply the program ASTRA runs on this Mac.
    static func locate(
        outside folder: String? = nil,
        environment: [String: String] = RuntimeProcessEnvironment.enriched(),
        directories: [String] = DevContainerBuildTool.directories,
        fileManager: FileManager = .default
    ) -> String? {
        func isOutside(_ path: String) -> Bool {
            guard path.hasPrefix("/") else { return false }
            guard let folder else { return true }
            let (place, project) = (real(path), real(folder))
            return place != project && !place.hasPrefix(project + "/")
        }
        let folders = directories + environment["PATH", default: ""].split(separator: ":").map(String.init)
        for folder in folders where isOutside(folder) {
            let found = RuntimePathResolver.detectExecutablePath(
                named: name, candidates: [(folder as NSString).appendingPathComponent(name)], environment: [:], fileManager: fileManager
            )
            // A link in a folder of the person's can still lead into the project.
            if !found.isEmpty, isOutside(found) { return found }
        }
        return nil
    }

    private static func real(_ path: String) -> String { URL(fileURLWithPath: path).resolvingSymlinksInPath().path }
}

/// One build of an image with features in it.
///
/// The tool runs on this Mac, so it is given as little as a build needs:
///
/// - Only its `build` command, with every path and name as an argument.
/// - A definition ASTRA writes into a folder of its own, holding the image or
///   Dockerfile build, the features and the users they are installed for, and
///   nothing else. The project's file is
///   never handed over, so nothing else it says (commands meant for this Mac,
///   raw Docker options, mounts) reaches the tool.
/// - A short list of this Mac's variables: where Docker and the person's Docker
///   sign-ins are, and how to reach the network.
///
/// The tool downloads each feature from the registry the project names and
/// runs its install script while the image is built, inside Docker. That is the
/// trust a Dockerfile build already has. ASTRA runs the container afterwards,
/// itself, like any other.
struct DevContainerFeatureBuild: Equatable, Sendable {
    var image: String
    var features: ExecutionEnvironmentFeatureBuild
    var dockerfilePath: String?
    var contextPath: String?
    var target: String?
    var arguments: [String: String] = [:]

    /// The variables of this Mac the tool is started with, besides `PATH` and
    /// its temporary folder.
    static let keptVariables: Set<String> = [
        "HOME", "USER", "LOGNAME", "LANG", "LC_ALL", "LC_CTYPE",
        "DOCKER_HOST", "DOCKER_CONTEXT", "DOCKER_CONFIG",
        "HTTP_PROXY", "HTTPS_PROXY", "NO_PROXY", "ALL_PROXY", "http_proxy", "https_proxy", "no_proxy", "all_proxy",
        "SSL_CERT_FILE", "SSL_CERT_DIR", "NODE_EXTRA_CA_CERTS"
    ]

    /// The definition the tool reads. Nil when it cannot be written safely: the
    /// tool fills in `${…}` from its own surroundings, and everything here was
    /// already filled in by ASTRA's rules, so none may be left.
    var definition: String? {
        var root: [String: Any] = [:]
        if let dockerfilePath {
            var build: [String: Any] = ["dockerfile": dockerfilePath]
            if let contextPath { build["context"] = contextPath }
            if let target { build["target"] = target }
            if !arguments.isEmpty { build["args"] = arguments }
            root["build"] = build
        } else if let base = features.baseImage {
            root["image"] = base
        } else {
            return nil
        }
        guard let listed = try? JSONSerialization.jsonObject(with: Data(features.features.utf8)) as? [String: Any],
              !listed.isEmpty else { return nil }
        root["features"] = listed
        if let order = features.installOrder, !order.isEmpty { root["overrideFeatureInstallOrder"] = order }
        // A feature's install script sets its tools up for these users.
        if let user = features.remoteUser { root["remoteUser"] = user }
        if let user = features.containerUser { root["containerUser"] = user }
        guard let data = try? JSONSerialization.data(
            withJSONObject: root, options: [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes]
        ) else { return nil }
        let text = String(decoding: data, as: UTF8.self)
        return text.contains("${") ? nil : text
    }

    /// `devcontainer build` and nothing else: never `up` or `exec`.
    static func toolArguments(image: String, folder: String, docker: String) -> [String] {
        [
            "build",
            "--workspace-folder", (folder as NSString).appendingPathComponent("workspace"),
            "--config", (folder as NSString).appendingPathComponent("workspace/.devcontainer/devcontainer.json"),
            "--image-name", image,
            "--docker-path", docker,
            "--user-data-folder", (folder as NSString).appendingPathComponent("data")
        ]
    }

    static func toolEnvironment(docker: DockerRuntimeResolution, tool: String, folder: String) -> [String: String] {
        var environment = docker.environment.filter { keptVariables.contains($0.key) }
        // The tool is a script; its interpreter is usually beside it.
        environment["PATH"] = RuntimeProcessEnvironment.deduplicatedPATH(
            [(tool as NSString).deletingLastPathComponent, docker.environment["PATH"] ?? ""]
        )
        // What the tool downloads goes where ASTRA removes it afterwards.
        environment["TMPDIR"] = (folder as NSString).appendingPathComponent("tmp")
        return environment
    }

    /// Writes the tool's folder, runs the build and removes the folder. Docker
    /// gives an image its name only once the build has finished, so one that is
    /// cancelled or runs out of time leaves nothing under the name.
    func run(
        tool: String,
        docker: DockerRuntimeResolution,
        runner: any BinaryRunner,
        timeout: TimeInterval,
        fileManager: FileManager = .default
    ) async -> Result<DockerImageBuildSummary, DockerImageBuildError> {
        guard let definition else {
            return .failure(.failed("ASTRA could not write the definition for the dev container build tool."))
        }
        let folder = fileManager.temporaryDirectory
            .appendingPathComponent("astra-feature-build-\(UUID().uuidString)", isDirectory: true).path
        defer { try? fileManager.removeItem(atPath: folder) }
        let settings = (folder as NSString).appendingPathComponent("workspace/.devcontainer")
        do {
            for part in ["workspace/.devcontainer", "tmp", "data"] {
                try fileManager.createDirectory(
                    atPath: (folder as NSString).appendingPathComponent(part), withIntermediateDirectories: true
                )
            }
            try definition.write(toFile: (settings as NSString).appendingPathComponent("devcontainer.json"), atomically: true, encoding: .utf8)
            if let lockfile = features.lockfilePath {
                // A copy: the tool writes to the lock file it finds.
                try fileManager.copyItem(atPath: lockfile, toPath: (settings as NSString).appendingPathComponent("devcontainer-lock.json"))
            }
        } catch {
            return .failure(.launchFailed(error.localizedDescription))
        }
        let arguments = Self.toolArguments(image: image, folder: folder, docker: docker.executablePath)
        let environment = Self.toolEnvironment(docker: docker, tool: tool, folder: folder)
        let result: RunResult
        if let process = runner as? ProcessBinaryRunner {
            // The tool starts Docker's own programs; they end with it.
            result = await process.run(
                path: tool, args: arguments, timeout: timeout, environment: environment,
                currentDirectory: folder, terminateProcessGroup: true
            )
        } else {
            result = await runner.run(path: tool, args: arguments, timeout: timeout, environment: environment)
        }
        switch result.outcome {
        case .exited(code: 0): return .success(DockerImageBuildSummary(image: image))
        case .timedOut: return .failure(.timedOut)
        case .cancelled: return .failure(.cancelled)
        case .launchFailed(let reason): return .failure(.launchFailed("The dev container build tool at \(tool) did not start. \(reason)"))
        case .exited: return .failure(.failed(Self.failure(result, tool: tool)))
        }
    }

    /// The tool answers on standard output with one line of JSON, and logs to
    /// standard error.
    private static func failure(_ result: RunResult, tool: String) -> String {
        struct Answer: Decodable { var message: String?; var description: String? }
        let answer = result.stdout.split(whereSeparator: \.isNewline).last
            .flatMap { try? JSONDecoder().decode(Answer.self, from: Data($0.utf8)) }
        let said = [answer?.message, answer?.description].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " ")
        // Its log ends with what went wrong.
        let log = result.stderr.split(whereSeparator: \.isNewline).suffix(6).joined(separator: "\n")
        let detail = said.isEmpty ? String(log.suffix(800)).trimmingCharacters(in: .whitespacesAndNewlines) : said
        return "The dev container build tool (\(tool)) could not build the image with its features. "
            + (detail.isEmpty ? "It exited with code \(result.exitCode ?? -1)." : detail)
    }
}

/// What an image built from a dev container definition says about itself, in
/// the label the dev container tools write. Each feature in the image, and the
/// definition the image was built from, has an entry there.
///
/// ASTRA starts every container the same way, so what an entry asks of the
/// container is not given. This says which, so that a feature that is
/// installed and cannot work is not a surprise.
enum DevContainerImageMetadata {
    static let label = "devcontainer.metadata"
    private static let commands = ["onCreateCommand", "updateContentCommand", "postCreateCommand", "postStartCommand", "postAttachCommand"]

    static func unmetNeeds(labels: [String: String]?) -> [ExecutionEnvironmentLeftOutItem] {
        guard let text = labels?[label], let parsed = try? JSONSerialization.jsonObject(with: Data(text.utf8)) else { return [] }
        let entries = (parsed as? [[String: Any]]) ?? (parsed as? [String: Any]).map { [$0] } ?? []
        var needs: [ExecutionEnvironmentLeftOutItem] = []
        func add(_ item: String, _ reason: String) {
            let entry = ExecutionEnvironmentLeftOutItem(item: item, reason: reason)
            if !needs.contains(entry) { needs.append(entry) }
        }
        for entry in entries {
            let owner = (entry["id"] as? String).map { "the feature \(clipped($0))" } ?? "the image's own definition"
            let outside = "Needed by \(owner), which is installed and will not work fully without it. "
            if entry["privileged"] as? Bool == true {
                add("Privileged mode", outside + "It would let the project's container act outside itself on this Mac.")
            }
            if let capabilities = entry["capAdd"] as? [Any], !capabilities.isEmpty {
                add("Added capabilities (\(list(capabilities)))", outside + "It would let the project's container act outside itself on this Mac.")
            }
            if let options = entry["securityOpt"] as? [Any], !options.isEmpty {
                add("Security options (\(list(options)))", outside + "It would let the project's container act outside itself on this Mac.")
            }
            for mount in entry["mounts"] as? [Any] ?? [] {
                guard let options = DevContainerFile.mountOptions(mount) else { continue }
                let (source, target) = (options["source"] ?? "", options["target"] ?? "")
                if DockerExecutionPlanner.isDockerSocketMount(rawPath: source) || source.hasSuffix("docker.sock") || target.hasSuffix("docker.sock") {
                    add("Docker socket", outside + "It would let the project's container control every container on this Mac.")
                } else {
                    add("Mount at \(clipped(target))", "Asked for by \(owner). ASTRA makes only the mounts the project's own definition names.")
                }
            }
            if let script = entry["entrypoint"] as? String, !script.isEmpty {
                add("Start script \(clipped(script))", "It belongs to \(owner). ASTRA starts every container the same way, so it does not run.")
            }
            for command in commands where hasContent(entry[command]) && entry["id"] != nil {
                add("Command \(command) of \(owner)", "ASTRA runs only the commands the project's own definition names.")
            }
        }
        return needs
    }

    private static func hasContent(_ value: Any?) -> Bool {
        if let text = value as? String { return !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        if let list = value as? [Any] { return !list.isEmpty }
        if let object = value as? [String: Any] { return !object.isEmpty }
        return false
    }

    private static func list(_ values: [Any]) -> String { clipped(values.map { "\($0)" }.joined(separator: ", ")) }
    private static func clipped(_ text: String) -> String { text.count > 120 ? String(text.prefix(120)) + "…" : text }
}
