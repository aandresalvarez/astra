import Foundation

/// The words a caller uses for the workspace tool on the route it has.
public struct WorkspaceToolNames: Equatable, Sendable {
    public var shell: String
    public var jobStart: String
    public var jobStatus: String
    public var jobTail: String
    public var jobWait: String
    public var diagnosticsRoute: String

    public static let mcp = WorkspaceToolNames(
        shell: "workspace_shell", jobStart: "workspace_job_start", jobStatus: "workspace_job_status",
        jobTail: "workspace_job_tail", jobWait: "workspace_job_wait", diagnosticsRoute: "docker_workspace_mcp"
    )

    public static let commandLine = WorkspaceToolNames(
        shell: "astra-workspace exec", jobStart: "`astra-workspace job start`", jobStatus: "`astra-workspace job status`",
        jobTail: "`astra-workspace job tail`", jobWait: "`astra-workspace job wait`", diagnosticsRoute: "docker_workspace_cli"
    )
}

/// `astra-workspace` as a shell command, for a provider that cannot take the
/// tool as an MCP server. Same executor, path mapping, refusals and jobs; only
/// the way in and the way the answer is printed differ. `exec` answers like
/// the command itself would: its output, its errors and its exit code.
public enum WorkspaceToolCLI {
    public static let commandName = "astra-workspace"
    public static let maximumExecSeconds = WorkspaceCommandRoutingPolicy.maxShortShellSeconds

    public enum Command: Codable, Equatable, Sendable {
        case exec(command: String, timeoutSeconds: Double?)
        case jobStart(command: String, timeoutSeconds: Double?, label: String?, progressProbe: String?)
        case jobStatus(jobID: String)
        case jobTail(jobID: String, stream: String, lines: Int)
        case jobWait(jobID: String, maxWaitSeconds: Double?)
        case jobCancel(jobID: String)
        case help

        /// Longer than the tool itself allows the command, so that its own
        /// answer arrives first.
        var replyTimeout: TimeInterval {
            switch self {
            case .exec: return WorkspaceCommandRoutingPolicy.maxShortShellSeconds + 30
            default: return WorkspaceCommandRoutingPolicy.maxJobWaitSeconds + 60
            }
        }

        /// Whether each of its seconds is one the parser accepts. A command
        /// that reaches ASTRA through the relay is decoded, not parsed, so
        /// this is checked again there.
        var secondsAreInRange: Bool {
            let seconds: Double?
            switch self {
            case .exec(_, let value), .jobStart(_, let value, _, _), .jobWait(_, let value): seconds = value
            case .jobStatus, .jobTail, .jobCancel, .help: seconds = nil
            }
            guard let seconds else { return true }
            return seconds.isFinite && seconds >= 1 && seconds <= Double(RemoteWorkspaceJobManager.maximumTimeoutSeconds)
        }
    }

    public struct Output: Equatable, Sendable {
        public var exitCode: Int32
        public var stdout: String
        public var stderr: String

        public init(exitCode: Int32, stdout: String = "", stderr: String = "") {
            self.exitCode = exitCode
            self.stdout = stdout
            self.stderr = stderr
        }
    }

    // MARK: - Running

    static func main(arguments: [String], environment: [String: String]) {
        let output = run(
            arguments: arguments, environment: environment,
            directory: FileManager.default.currentDirectoryPath, inputIsWaiting: WorkspaceToolInput.isWaiting()
        )
        FileHandle.standardOutput.write(Data(output.stdout.utf8))
        FileHandle.standardError.write(Data(output.stderr.utf8))
        exit(output.exitCode)
    }

    public static func run(
        arguments: [String], environment: [String: String], directory: String, inputIsWaiting: Bool = false
    ) -> Output {
        let command: Command
        do {
            command = try parse(arguments)
        } catch {
            return Output(exitCode: 2, stderr: "\(error.localizedDescription)\n\n\(usage)\n")
        }
        guard command != .help else { return Output(exitCode: 0, stdout: usage + "\n") }
        guard !inputIsWaiting else { return Output(exitCode: 2, stderr: inputMessage + "\n") }
        if let relay = WorkspaceCommandRelayClient(environment: environment) {
            return relay.run(command, directory: directory)
        }
        do {
            return run(command, configuration: try .fromEnvironment(environment), directory: directory)
        } catch {
            return Output(exitCode: 1, stderr: "\(unavailableMessage) \(error.localizedDescription)\n")
        }
    }

    /// Runs one command with the container the configuration names.
    public static func run(_ command: Command, configuration base: WorkspaceToolConfiguration, directory: String?) -> Output {
        var configuration = base
        configuration.toolNames = .commandLine
        configuration.workdir = base.containerDirectory(forHostDirectory: directory)
        let executor = DockerWorkspaceCommandExecutor(configuration: configuration)
        return run(
            command, executor: executor,
            jobManager: DockerWorkspaceJobManager(configuration: configuration, executor: executor),
            recorder: WorkspaceToolDiagnosticsRecorder(configuration: configuration)
        )
    }

    static func run(
        _ command: Command, executor: WorkspaceCommandExecutor, jobManager: WorkspaceJobManaging,
        recorder: WorkspaceToolDiagnosticsRecorder?
    ) -> Output {
        switch command {
        case .help:
            return Output(exitCode: 0, stdout: usage + "\n")
        case .exec(let text, let timeout):
            let seconds = timeout ?? WorkspaceCommandRoutingPolicy.maxShortShellSeconds
            let result = executor.run(command: text, timeoutSeconds: seconds)
            recorder?.recordShell(
                toolName: "exec", command: text, mappedCommand: result.routedCommand,
                workingDirectory: result.workingDirectory, timeoutSeconds: seconds, result: result
            )
            let note = result.timedOut
                ? "\(commandName): the command was stopped after \(Int(seconds)) seconds. Use `\(commandName) job start` for longer work." : ""
            return Output(
                exitCode: result.exitCode, stdout: result.stdout,
                stderr: [ending(result.stderr), ending(note)].joined()
            )
        case .jobStart(let text, let timeout, let label, let probe):
            let job = jobManager.start(command: text, timeoutSeconds: timeout, label: label, progressProbe: probe)
            recorder?.recordJob(toolName: "job start", command: text, job: job)
            return output(job)
        case .jobStatus(let jobID):
            let job = jobManager.status(jobID: jobID)
            recorder?.recordJob(toolName: "job status", command: nil, job: job)
            return output(job)
        case .jobTail(let jobID, let stream, let lines):
            let tail = jobManager.tail(jobID: jobID, stream: stream, lines: lines)
            recorder?.recordTail(toolName: "job tail", jobID: jobID, stream: stream, lines: lines)
            return Output(exitCode: 0, stdout: WorkspaceToolText.describe(tail) + "\n")
        case .jobWait(let jobID, let seconds):
            let limit = WorkspaceCommandRoutingPolicy.maxJobWaitSeconds
            let timeout = min(seconds ?? limit, limit)
            let job = jobManager.wait(jobID: jobID, timeoutSeconds: timeout)
            recorder?.recordJob(toolName: "job wait", command: nil, job: job, timeoutSeconds: timeout)
            return output(job)
        case .jobCancel(let jobID):
            let job = jobManager.cancel(jobID: jobID)
            recorder?.recordJob(toolName: "job cancel", command: nil, job: job)
            return output(job)
        }
    }

    private static func output(_ job: WorkspaceManagedJobRecord) -> Output {
        Output(
            exitCode: job.status == .failed || job.status == .timedOut ? 1 : 0,
            stdout: WorkspaceToolText.describe(job) + "\n"
        )
    }

    private static func ending(_ text: String) -> String {
        text.isEmpty || text.hasSuffix("\n") ? text : text + "\n"
    }

    // MARK: - Parsing

    public static func parse(_ arguments: [String]) throws -> Command {
        guard let subcommand = arguments.first else { return .help }
        let rest = Array(arguments.dropFirst())
        switch subcommand {
        case "exec":
            let (options, words) = try leading(rest, allowed: ["--timeout"])
            return .exec(command: try shellCommand(words, after: "exec"), timeoutSeconds: try seconds(options["--timeout"], "--timeout"))
        case "job":
            return try parseJob(rest)
        case "help", "--help", "-h":
            return .help
        default:
            throw WorkspaceToolError("Unknown subcommand `\(subcommand)`.")
        }
    }

    private static func parseJob(_ arguments: [String]) throws -> Command {
        guard let action = arguments.first else { throw WorkspaceToolError("job needs start, status, tail, wait or cancel.") }
        let rest = Array(arguments.dropFirst())
        switch action {
        case "start":
            let (options, words) = try leading(rest, allowed: ["--timeout", "--label", "--progress-probe"])
            return .jobStart(
                command: try shellCommand(words, after: "job start"), timeoutSeconds: try seconds(options["--timeout"], "--timeout"),
                label: options["--label"], progressProbe: options["--progress-probe"]
            )
        case "status":
            return .jobStatus(jobID: try jobID(rest, allowed: [], action: action).id)
        case "cancel":
            return .jobCancel(jobID: try jobID(rest, allowed: [], action: action).id)
        case "wait":
            let (id, options) = try jobID(rest, allowed: ["--max-wait"], action: action)
            return .jobWait(jobID: id, maxWaitSeconds: try seconds(options["--max-wait"], "--max-wait"))
        case "tail":
            let (id, options) = try jobID(rest, allowed: ["--stream", "--lines"], action: action)
            let stream = options["--stream"] ?? "stdout"
            guard ["stdout", "stderr"].contains(stream) else { throw WorkspaceToolError("--stream is stdout or stderr.") }
            guard let lines = Int(options["--lines"] ?? "120"), lines > 0 else { throw WorkspaceToolError("--lines must be a positive number.") }
            return .jobTail(jobID: id, stream: stream, lines: lines)
        default:
            throw WorkspaceToolError("Unknown job action `\(action)`.")
        }
    }

    /// The options before the command. The command starts at `--`, or at the
    /// first word that is not an option: everything from there is its own.
    private static func leading(_ arguments: [String], allowed: Set<String>) throws -> ([String: String], [String]) {
        var options: [String: String] = [:]
        var index = 0
        while index < arguments.count {
            let word = arguments[index]
            if word == "--" { return (options, Array(arguments[(index + 1)...])) }
            guard word.hasPrefix("--") else { return (options, Array(arguments[index...])) }
            index = try readOption(at: index, in: arguments, allowed: allowed, into: &options)
        }
        return (options, [])
    }

    private static func jobID(_ arguments: [String], allowed: Set<String>, action: String) throws -> (id: String, options: [String: String]) {
        var options: [String: String] = [:]
        var ids: [String] = []
        var index = 0
        while index < arguments.count {
            if arguments[index].hasPrefix("--") {
                index = try readOption(at: index, in: arguments, allowed: allowed, into: &options)
            } else {
                ids.append(arguments[index])
                index += 1
            }
        }
        guard ids.count == 1, !ids[0].isEmpty else { throw WorkspaceToolError("job \(action) takes exactly one job_id.") }
        return (ids[0], options)
    }

    /// Reads `--name value` or `--name=value` and says where the next word is.
    private static func readOption(
        at index: Int, in arguments: [String], allowed: Set<String>, into options: inout [String: String]
    ) throws -> Int {
        let parts = arguments[index].split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        guard allowed.contains(parts[0]) else { throw WorkspaceToolError("Unknown option `\(parts[0])`.") }
        if parts.count == 2 {
            options[parts[0]] = parts[1]
            return index + 1
        }
        guard index + 1 < arguments.count, arguments[index + 1] != "--" else { throw WorkspaceToolError("\(parts[0]) needs a value.") }
        options[parts[0]] = arguments[index + 1]
        return index + 2
    }

    private static func seconds(_ value: String?, _ option: String) throws -> Double? {
        guard let value else { return nil }
        // The upper bound keeps every later conversion to whole seconds in range.
        let limit = Double(RemoteWorkspaceJobManager.maximumTimeoutSeconds)
        guard let seconds = Double(value), seconds.isFinite, seconds > 0, seconds <= limit else {
            throw WorkspaceToolError("\(option) must be a number of seconds from 1 to \(Int(limit)).")
        }
        return max(1, seconds)
    }

    /// One word is shell text, so pipes and `&&` run in the container. Several
    /// are a program and its arguments, which reach it as they were given.
    private static func shellCommand(_ words: [String], after subcommand: String) throws -> String {
        let command = words.count == 1 ? words[0] : words.map(quoted).joined(separator: " ")
        guard !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw WorkspaceToolError("\(subcommand) needs a command after `--`.")
        }
        return command
    }

    private static func quoted(_ word: String) -> String {
        guard word.isEmpty || word.range(of: #"[^A-Za-z0-9_@%+=:,./-]"#, options: .regularExpression) != nil else { return word }
        return "'" + word.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    static let unavailableMessage = "The project's container is not available to this command."
    static let inputMessage = "\(commandName) does not pass standard input to the container. "
        + "Write the input to a file in the project and name that file in the command."

    public static let usage = """
    Runs commands of the project inside its container.

      \(commandName) exec [--timeout <seconds>] -- '<shell command>'
      \(commandName) job start [--timeout <seconds>] [--label <text>] [--progress-probe <name>] -- '<shell command>'
      \(commandName) job status <job_id>
      \(commandName) job tail <job_id> [--stream stdout|stderr] [--lines <count>]
      \(commandName) job wait <job_id> [--max-wait <seconds>]
      \(commandName) job cancel <job_id>

    Quote the whole shell command, so that pipes and && run in the container too.
    exec is for commands of up to \(Int(WorkspaceCommandRoutingPolicy.maxShortShellSeconds)) seconds. Start builds, tests and installs with job start.
    """
}

extension WorkspaceToolConfiguration {
    /// Where a command given in this host folder runs: the same folder in the
    /// container when it is inside the project, else the project's own.
    func containerDirectory(forHostDirectory directory: String?) -> String {
        guard let directory, directory.hasPrefix("/") else { return workdir }
        func canonical(_ path: String) -> String { URL(fileURLWithPath: path).resolvingSymlinksInPath().path }
        let caller = canonical(directory)
        // The most specific host folder decides, as the path mapper does.
        let covering = mounts.map { (mount: $0, host: canonical($0.hostPath)) }
            .filter { caller == $0.host || caller.hasPrefix($0.host + "/") }
        guard let best = covering.max(by: { $0.host.count < $1.host.count }) else { return workdir }
        let path = best.mount.containerPath + caller.dropFirst(best.host.count)
        return path == workdir || path.hasPrefix(workdir + "/") ? path : workdir
    }
}

/// Whether the caller wrote something for the command to read, as a heredoc or
/// a pipe does. The container does not get it, and a program that read nothing
/// would look as if it had worked.
enum WorkspaceToolInput {
    /// `FIONREAD`, a macro Swift does not import.
    private static let bytesWaitingRequest: UInt = 0x4004_667F

    static func isWaiting(descriptor: Int32 = STDIN_FILENO, milliseconds: Int32 = 100) -> Bool {
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { return false }
        switch info.st_mode & S_IFMT {
        case S_IFREG:
            return info.st_size > max(0, lseek(descriptor, 0, SEEK_CUR))
        case S_IFIFO:
            var request = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
            guard poll(&request, 1, milliseconds) > 0 else { return false }
            var available: Int32 = 0
            return ioctl(descriptor, bytesWaitingRequest, &available) == 0 && available > 0
        default:
            return false
        }
    }
}
