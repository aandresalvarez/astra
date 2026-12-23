import Foundation
import ASTRACore

/// Reads one `devcontainer.json` into the parts ASTRA applies and the parts it
/// leaves out. It does not touch the disk beyond the file's own text, and it
/// decides nothing about whether the result can run: `ContainerDefinitionResolver`
/// does.
///
/// A property that asks for something outside ASTRA's boundary always ends in
/// `leftOut`. A property that only configures an editor is ignored.
struct DevContainerFile {
    struct Build: Equatable {
        /// Relative to the folder that holds the file, as written.
        var dockerfile: String
        var context: String
        var target: String?
        var arguments: [String: String]
    }

    enum Source: Equatable {
        case image(String)
        case build(Build)
        case compose
        case none
    }

    enum ReadError: Error, Equatable {
        case notJSON
    }

    var name: String?
    var source: Source
    /// With `.compose`: the Compose files as written, relative to the folder
    /// that holds this file, the service to work in, and the services the
    /// definition asks to start with it.
    var composeFiles: [String] = []
    var composeService: String?
    var composeRunServices: [String] = []
    /// Set when a substitution in the image, the build or the path has no value.
    var blockedReason: String?
    var workspacePath: String?
    var user: String?
    var variables: [String: String] = [:]
    var volumes: [ExecutionEnvironmentNamedVolume] = []
    var setupCommands: [ExecutionEnvironmentSetupCommand] = []
    var leftOut: [ExecutionEnvironmentLeftOutItem] = []
    /// The features a build tool could install. `nil` when the file lists none.
    var features: Features?

    struct Features: Equatable {
        /// The file's `features` as JSON, keys sorted and substitutions made.
        var json: String
        var ids: [String]
        var installOrder: [String]?
        /// `remoteUser` and `containerUser`, which a feature's install script
        /// is told. One that cannot be filled in is absent, and reported.
        var remoteUser: String?
        var containerUser: String?

        var summary: String { DevContainerFile.summary(ids) }
    }

    private var substitutions: DevContainerVariables

    init(
        text: String,
        workspaceFolder: String,
        definitionPath: String,
        hostEnvironment: [String: String],
        checkoutPath: String? = nil,
        serviceVariables: [String: String] = [:]
    ) throws {
        // JSON5 is a superset of what these files may hold: comments and
        // trailing commas.
        guard let root = (try? JSONSerialization.jsonObject(
            with: Data(text.trimmingCharacters(in: CharacterSet(charactersIn: "\u{feff}")).utf8),
            options: [.json5Allowed]
        )) as? [String: Any] else { throw ReadError.notJSON }

        substitutions = DevContainerVariables(
            localWorkspaceFolder: workspaceFolder,
            devcontainerID: String(ContainerDefinitionFingerprint.digest([definitionPath]).prefix(52)),
            hostEnvironment: hostEnvironment
        )
        substitutions.serviceEnvironment = serviceVariables
        source = .none
        name = (root["name"] as? String).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        if name?.isEmpty == true { name = nil }

        readWorkspacePath(root, workspaceFolder: workspaceFolder, checkoutPath: checkoutPath)
        readSource(root)
        // As Docker starts the container: what `runArgs` sets is there before
        // `remoteEnv`, which is only for the commands, and which wins.
        readVariables(root, "containerEnv")
        user = (root["remoteUser"] as? String) ?? (root["containerUser"] as? String)
        if let written = user { user = value(written, for: "The container user") }
        readMounts(root)
        readBoundaryRequests(root)
        readRunArguments(root)
        readVariables(root, "remoteEnv")
        readSetupCommands(root)
    }

    // MARK: - Applied parts

    /// `checkoutPath` is where a Compose service mounts the folder, when the
    /// definition works in one: the checkout's place is then that service's to say.
    private mutating func readWorkspacePath(_ root: [String: Any], workspaceFolder: String, checkoutPath: String?) {
        let standard = checkoutPath ?? "/workspaces/\((workspaceFolder as NSString).lastPathComponent)"
        var path: String?
        var folderToOpen: String?
        if let written = root["workspaceFolder"] as? String {
            let expansion = substitutions.expand(written)
            if let reason = expansion.unresolved.first?.reason { blockedReason = "The workspace folder cannot be read. \(reason)" }
            path = expansion.value
        }
        folderToOpen = path
        // A folder inside the checkout at its standard place, or above it,
        // says where an editor opens, not where the checkout goes.
        if let folder = path,
           folder == "/" || folder.hasPrefix(standard + "/") || standard.hasPrefix(folder + "/") { path = standard }

        substitutions.containerWorkspaceFolder = folderToOpen
        if let mount = root["workspaceMount"], let options = Self.mountOptions(mount) {
            let target = substitutions.expand(options["target"] ?? "")
            let source = substitutions.expand(options["source"] ?? "")
            let isBind = (options["type"] ?? "volume") == "bind"
            // With a part missing it would be another folder or another path.
            if isBind, let reason = (source.unresolved + target.unresolved).first?.reason {
                blockedReason = "The workspace mount cannot be read. \(reason)"
            }
            let isCheckout = isBind && source.unresolved.isEmpty
                && WorkspacePathPresentation.standardizedPath(source.value) == WorkspacePathPresentation.standardizedPath(workspaceFolder)
            if isCheckout, !target.value.isEmpty {
                path = target.value
            } else {
                leftOut.append(.init(
                    item: "Workspace mount",
                    reason: "It mounts something other than this workspace folder. ASTRA mounts the folder itself."
                ))
            }
        }
        workspacePath = path ?? standard
        substitutions.containerWorkspaceFolder = folderToOpen ?? workspacePath
    }

    private mutating func readSource(_ root: [String: Any]) {
        if let files = root["dockerComposeFile"] {
            source = .compose
            composeFiles = ((files as? [String]) ?? (files as? String).map { [$0] } ?? [])
                .map { required($0, "Compose file path") }
            composeService = (root["service"] as? String).map { required($0, "Compose service") }
            composeRunServices = root["runServices"] as? [String] ?? []
            return
        }
        let build = root["build"] as? [String: Any] ?? [:]
        // `dockerFile` and `context` at the top level are the older spelling.
        if let dockerfile = (build["dockerfile"] as? String) ?? (root["dockerFile"] as? String) {
            var arguments: [String: String] = [:]
            for (key, raw) in (build["args"] as? [String: Any] ?? [:]).sorted(by: { $0.key < $1.key }) {
                guard let text = Self.scalar(raw) else { continue }
                guard Self.isVariableName(key) else {
                    leftOut.append(.init(item: "Build argument \(key)", reason: "Its name is not one Docker accepts."))
                    continue
                }
                if let value = value(text, for: "Build argument \(key)") { arguments[key] = value }
            }
            source = .build(Build(
                dockerfile: required(dockerfile, "Dockerfile path"),
                context: required((build["context"] as? String) ?? (root["context"] as? String) ?? ".", "build context"),
                target: (build["target"] as? String).map { required($0, "build stage") },
                arguments: arguments
            ))
            if let options = build["options"] as? [Any], !options.isEmpty {
                leftOut.append(.init(
                    item: "Build options \(Self.summary(options))",
                    reason: "ASTRA builds with the stage, context and arguments only."
                ))
            }
        } else if let image = root["image"] as? String {
            source = .image(required(image, "image"))
        }
    }

    private mutating func readVariables(_ root: [String: Any], _ property: String) {
        // `remoteEnv` may refer to what the container was started with.
        substitutions.containerEnvironment = variables
        substitutions.keepsImageVariables = true
        defer { substitutions.keepsImageVariables = false }
        for (key, raw) in (root[property] as? [String: Any] ?? [:]).sorted(by: { $0.key < $1.key }) {
            // `null` in `remoteEnv` means "leave the container's value alone".
            guard let text = Self.scalar(raw) else { continue }
            setVariable(key, to: text)
        }
        substitutions.containerEnvironment = variables
    }

    private mutating func setVariable(_ key: String, to text: String) {
        guard Self.isVariableName(key) else {
            leftOut.append(.init(item: "Variable \(key)", reason: "Its name is not one a shell accepts."))
            return
        }
        if let value = value(text, for: "Variable \(key)") { variables[key] = value }
    }

    private mutating func readMounts(_ root: [String: Any]) {
        for mount in root["mounts"] as? [Any] ?? [] {
            guard let options = Self.mountOptions(mount) else {
                leftOut.append(.init(item: "Mount \(Self.summary([mount]))", reason: "ASTRA could not read it."))
                continue
            }
            readMount(options)
        }
    }

    private mutating func readMount(_ options: [String: String]) {
        let source = substitutions.expand(options["source"] ?? "")
        let target = substitutions.expand(options["target"] ?? "")
        let type = options["type"] ?? "volume"
        let label = "Mount at \(target.value)"
        if let reason = (source.unresolved + target.unresolved).first?.reason {
            leftOut.append(.init(item: label, reason: reason))
            return
        }
        switch type {
        case "volume":
            guard let path = ContainerWorkspacePath.normalized(target.value), path != workspacePath else {
                leftOut.append(.init(item: label, reason: "ASTRA cannot mount a volume there."))
                return
            }
            // A volume with no name is still kept apart from the checkout, so
            // it is named after where it goes.
            let name = source.value.isEmpty
                ? path.split(separator: "/").joined(separator: "-")
                : source.value
            guard name.range(of: #"^[A-Za-z0-9][A-Za-z0-9_.-]*$"#, options: .regularExpression) != nil else {
                leftOut.append(.init(item: label, reason: "The volume's name is not one Docker accepts."))
                return
            }
            volumes.removeAll { $0.containerPath == path }
            volumes.append(.init(name: name, containerPath: path))
        case "bind":
            leftOut.append(Self.leftOutBind(source: source.value, target: target.value, workspaceFolder: substitutions.localWorkspaceFolder))
        default:
            leftOut.append(.init(item: label, reason: "ASTRA does not create mounts of type \(type)."))
        }
    }

    private mutating func readSetupCommands(_ root: [String: Any]) {
        substitutions.keepsImageVariables = true
        defer { substitutions.keepsImageVariables = false }
        let phases: [(String, ExecutionEnvironmentSetupCommand.Phase)] = [
            ("onCreateCommand", .create), ("updateContentCommand", .create), ("postCreateCommand", .create),
            ("postStartCommand", .start)
        ]
        for (property, phase) in phases {
            guard let raw = root[property] else { continue }
            // An object runs its commands at the same time; order is not part
            // of it, so a stable one is chosen.
            let written: [Any] = (raw as? [String: Any]).map { $0.sorted { $0.key < $1.key }.map(\.value) } ?? [raw]
            for command in written {
                let arguments: [String]
                if let line = command as? String {
                    guard !line.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
                    arguments = ["/bin/sh", "-c", line]
                } else if let words = command as? [String], !words.isEmpty {
                    arguments = words
                } else {
                    if !(command is NSNull) {
                        leftOut.append(.init(item: "Command \(property)", reason: "ASTRA could not read it."))
                    }
                    continue
                }
                let expansions = arguments.map(substitutions.expand)
                if let reason = expansions.flatMap(\.unresolved).first?.reason {
                    leftOut.append(.init(item: "Command \(property)", reason: reason))
                    continue
                }
                setupCommands.append(.init(phase: phase, group: property, arguments: expansions.map(\.value)))
            }
        }
    }

    // MARK: - Left out

    private mutating func readBoundaryRequests(_ root: [String: Any]) {
        if root["privileged"] as? Bool == true { leaveOut(.privileged) }
        if let capabilities = root["capAdd"] as? [Any], !capabilities.isEmpty {
            leaveOut(.capabilities, detail: Self.summary(capabilities))
        }
        if let options = root["securityOpt"] as? [Any], !options.isEmpty {
            leaveOut(.securityOptions, detail: Self.summary(options))
        }
        let published = Self.list(root["appPort"]) + Self.list(root["forwardPorts"])
        if !published.isEmpty { leaveOut(.ports, detail: Self.summary(published)) }
        if Self.hasContent(root["initializeCommand"]) {
            leftOut.append(.init(
                item: "Command initializeCommand",
                reason: "It is meant to run on this Mac. A project's setup runs only inside its container."
            ))
        }
        if Self.hasContent(root["postAttachCommand"]) {
            leftOut.append(.init(item: "Command postAttachCommand", reason: "It runs when an editor attaches, and ASTRA does not attach one."))
        }
        readFeatures(root)
    }

    /// Features are installed by the dev container build tool or not at all:
    /// `ContainerDefinitionResolver` decides which. The tool is handed a
    /// definition ASTRA writes, never the project's file, so a feature that is
    /// a folder beside that file cannot be one of them.
    private mutating func readFeatures(_ root: [String: Any]) {
        guard let written = root["features"] as? [String: Any], !written.isEmpty else { return }
        var kept: [String: Any] = [:]
        for (id, options) in written.sorted(by: { $0.key < $1.key }) {
            let label = "Feature \(Self.clipped(id))"
            if id.hasPrefix(".") || id.hasPrefix("/") {
                leftOut.append(.init(
                    item: label,
                    reason: "It is a folder of this project. ASTRA installs only features that are published, so the tools it adds are missing."
                ))
                continue
            }
            var unresolved: DevContainerVariables.Unresolved?
            let settled = settle(options, unresolved: &unresolved)
            if let unresolved {
                leftOut.append(.init(item: label, reason: unresolved.reason))
                continue
            }
            kept[id] = settled
        }
        guard !kept.isEmpty, let json = try? JSONSerialization.data(
            withJSONObject: kept, options: [.sortedKeys, .withoutEscapingSlashes]
        ) else { return }
        features = Features(
            json: String(decoding: json, as: UTF8.self),
            ids: kept.keys.sorted(),
            installOrder: (root["overrideFeatureInstallOrder"] as? [Any])?.compactMap { $0 as? String },
            remoteUser: settledUser(root["remoteUser"]), containerUser: settledUser(root["containerUser"])
        )
    }

    private func settledUser(_ written: Any?) -> String? {
        guard let written = written as? String else { return nil }
        let expansion = substitutions.expand(written)
        let user = expansion.value.trimmingCharacters(in: .whitespacesAndNewlines)
        return expansion.unresolved.isEmpty && !user.isEmpty ? user : nil
    }

    /// A feature's options with their substitutions made, whatever their shape.
    private func settle(_ value: Any, unresolved: inout DevContainerVariables.Unresolved?) -> Any {
        if let text = value as? String {
            let expansion = substitutions.expand(text)
            unresolved = unresolved ?? expansion.unresolved.first
            return expansion.value
        }
        if let object = value as? [String: Any] {
            var settled: [String: Any] = [:]
            for (key, inner) in object { settled[key] = settle(inner, unresolved: &unresolved) }
            return settled
        }
        if let list = value as? [Any] {
            var settled: [Any] = []
            for inner in list { settled.append(settle(inner, unresolved: &unresolved)) }
            return settled
        }
        return value
    }

    /// `runArgs` are raw `docker run` options. The few that only describe the
    /// container's inside are applied; every other one is left out, so an
    /// option ASTRA does not know is never passed on.
    private mutating func readRunArguments(_ root: [String: Any]) {
        guard let raw = root["runArgs"] as? [Any], !raw.isEmpty else { return }
        var arguments = raw.compactMap(Self.scalar)[...]
        while let argument = arguments.popFirst() {
            var option = argument
            var inline: String?
            if argument.hasPrefix("--"), let equals = argument.firstIndex(of: "=") {
                option = String(argument[..<equals])
                inline = String(argument[argument.index(after: equals)...])
            } else if argument.hasPrefix("-"), !argument.hasPrefix("--"), argument.count > 2 {
                option = String(argument.prefix(2))
                inline = String(argument.dropFirst(2))
            }
            // Options that stand alone; `--privileged=false` asks for nothing.
            if ["--privileged", "--init", "--rm", "-i", "-t", "-d", "--interactive", "--tty", "--detach"].contains(option) {
                if option == "--privileged", inline != "false" { leaveOut(.privileged) }
                continue
            }
            if inline == nil, let next = arguments.first, !next.hasPrefix("-") { inline = arguments.popFirst() }
            let value = inline ?? ""
            switch option {
            case "--env", "-e":
                if let equals = value.firstIndex(of: "=") {
                    setVariable(String(value[..<equals]), to: String(value[value.index(after: equals)...]))
                } else if !value.isEmpty {
                    leftOut.append(.init(
                        item: "Variable \(value)",
                        reason: DevContainerVariables.Unresolved.hostVariable(value).reason
                    ))
                }
            case "--user", "-u": if user == nil { user = self.value(value, for: "The container user") }
            // ASTRA names its own containers.
            case "--name", "--hostname", "-h": break
            case "--mount": readMount(Self.mountOptions(value) ?? [:])
            case "--volume", "-v": readMount(Self.volumeOptions(value))
            case "--cap-add": leaveOut(.capabilities, detail: value)
            case "--security-opt": leaveOut(.securityOptions, detail: value)
            case "--publish", "-p", "--publish-all", "-P": leaveOut(.ports, detail: value)
            case "--network", "--net":
                if value == "host" {
                    leaveOut(.hostNetwork)
                } else if value != "bridge", value != "default" {
                    leftOut.append(.init(item: "Network \(value)", reason: "ASTRA runs the container on Docker's default network."))
                }
            default:
                leftOut.append(.init(
                    item: "Docker option \(Self.clipped([option, value].filter { !$0.isEmpty }.joined(separator: " ")))",
                    reason: "ASTRA chooses how the container is started."
                ))
            }
        }
    }

    private enum Request {
        case privileged, capabilities, securityOptions, hostNetwork, ports

        var item: String {
            switch self {
            case .privileged: return "Privileged mode"
            case .capabilities: return "Added capabilities"
            case .securityOptions: return "Security options"
            case .hostNetwork: return "Host networking"
            case .ports: return "Published ports"
            }
        }

        var reason: String {
            switch self {
            case .privileged, .capabilities, .securityOptions:
                return "It would let the project's container act outside itself on this Mac."
            case .hostNetwork:
                return "It would put the container on this Mac's own network."
            case .ports:
                return "ASTRA does not open the container's ports on this Mac."
            }
        }
    }

    private mutating func leaveOut(_ request: Request, detail: String = "") {
        let item = detail.isEmpty ? request.item : "\(request.item) (\(Self.clipped(detail)))"
        let entry = ExecutionEnvironmentLeftOutItem(item: item, reason: request.reason)
        if !leftOut.contains(entry) { leftOut.append(entry) }
    }

    static func leftOutBind(
        source: String, target: String, workspaceFolder: String
    ) -> ExecutionEnvironmentLeftOutItem {
        if DockerExecutionPlanner.isDockerSocketMount(rawPath: source) || target.hasSuffix("docker.sock") {
            return .init(item: "Docker socket", reason: "It would let the project's container control every container on this Mac.")
        }
        let folder = WorkspacePathPresentation.standardizedPath(workspaceFolder)
        let path = WorkspacePathPresentation.standardizedPath(source)
        if path == folder || path.hasPrefix(folder + "/") {
            return .init(item: "Mount at \(target)", reason: "ASTRA mounts the workspace folder once, and this folder is already inside it.")
        }
        return .init(item: "Mount at \(target)", reason: "It mounts a folder of this Mac from outside the workspace.")
    }

    // MARK: - Values

    /// The text with its substitutions made, or `nil` after reporting the one
    /// that could not be.
    private mutating func value(_ text: String, for item: String) -> String? {
        let expansion = substitutions.expand(text)
        guard let blocked = expansion.unresolved.first else { return expansion.value }
        leftOut.append(.init(item: item, reason: blocked.reason))
        return nil
    }

    private mutating func required(_ text: String, _ part: String) -> String {
        let expansion = substitutions.expand(text)
        if let blocked = expansion.unresolved.first, blockedReason == nil {
            blockedReason = "The \(part) cannot be read. \(blocked.reason)"
        }
        return expansion.value
    }

    static func isVariableName(_ name: String) -> Bool {
        name.range(of: #"^[A-Za-z_][A-Za-z0-9_]*$"#, options: .regularExpression) != nil
    }

    private static func scalar(_ value: Any) -> String? {
        if let text = value as? String { return text }
        guard let number = value as? NSNumber else { return nil }
        return CFGetTypeID(number) == CFBooleanGetTypeID() ? (number.boolValue ? "true" : "false") : number.stringValue
    }

    private static func list(_ value: Any?) -> [Any] {
        guard let value, !(value is NSNull) else { return [] }
        return value as? [Any] ?? [value]
    }

    private static func hasContent(_ value: Any?) -> Bool {
        if let text = value as? String { return !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        if let list = value as? [Any] { return !list.isEmpty }
        if let object = value as? [String: Any] { return !object.isEmpty }
        return false
    }

    private static func summary(_ values: [Any]) -> String {
        clipped(values.map { scalar($0) ?? "…" }.joined(separator: ", "))
    }

    private static func clipped(_ text: String) -> String {
        text.count > 120 ? String(text.prefix(120)) + "…" : text
    }

    /// A mount as Docker's `--mount` writes it, or the same keys as an object.
    static func mountOptions(_ mount: Any) -> [String: String]? {
        var options: [String: String] = [:]
        if let object = mount as? [String: Any] {
            for (key, value) in object { options[key] = scalar(value) }
        } else if let text = mount as? String {
            for field in text.split(separator: ",") {
                let pair = field.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
                options[pair[0].trimmingCharacters(in: .whitespaces)] = pair.count > 1 ? pair[1] : "true"
            }
        }
        options["source"] = options["source"] ?? options["src"]
        options["target"] = options["target"] ?? options["dst"] ?? options["destination"]
        return options["target"] == nil ? nil : options
    }

    /// A mount as Docker's `-v` writes it: `[source:]target[:mode]`.
    static func volumeOptions(_ text: String) -> [String: String] {
        // A `:` inside `${localEnv:HOME}` does not separate fields.
        var fields = [""]
        var depth = 0
        for character in text {
            if character == "{" { depth += 1 } else if character == "}" { depth -= 1 }
            if character == ":", depth == 0 { fields.append("") } else { fields[fields.count - 1].append(character) }
        }
        guard fields.count > 1 else { return ["type": "volume", "target": text] }
        let isPath = fields[0].contains("/") || fields[0].hasPrefix(".") || fields[0].hasPrefix("~") || fields[0].hasPrefix("$")
        return ["type": isPath ? "bind" : "volume", "source": fields[0], "target": fields[1]]
    }
}
