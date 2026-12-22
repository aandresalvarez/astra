import Foundation
import Testing
@testable import WorkspaceToolSupport

/// `astra-workspace` typed in a shell. The container is a `docker` stand-in
/// that logs each call, so what reaches it is what is checked.
@Suite("Workspace tool command line", .serialized)
struct WorkspaceToolCLITests {
    /// A project folder and a `docker` that runs the script it is given.
    final class Fixture {
        let root: URL
        let project: URL
        let configuration: WorkspaceToolConfiguration

        init(execute: String = "echo out; echo err >&2; exit 7") throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent("astra-cli-\(UUID().uuidString)", isDirectory: true)
            project = root.appendingPathComponent("project", isDirectory: true)
            try FileManager.default.createDirectory(at: project.appendingPathComponent("sub"), withIntermediateDirectories: true)
            let docker = root.appendingPathComponent("docker")
            try """
            #!/bin/sh
            printf '%s\\n' "$*" >> '\(root.path)/docker.log'
            case "$1" in
              inspect) echo "true 2026-01-01T00:00:00Z"; exit 0;;
              exec) \(execute);;
            esac
            """.write(to: docker, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: docker.path)
            configuration = WorkspaceToolConfiguration(
                dockerExecutable: docker.path, image: "project:1", containerName: "astra-test", workdir: "/workspace",
                network: "bridge", taskID: "task-1", runID: "run-1",
                mounts: [WorkspaceDockerMount(hostPath: project.path, containerPath: "/workspace", access: "rw", role: "workspace")],
                dockerClientConfigPath: root.appendingPathComponent("client").path
            )
        }

        var log: String { (try? String(contentsOf: root.appendingPathComponent("docker.log"), encoding: .utf8)) ?? "" }
        func remove() { try? FileManager.default.removeItem(at: root) }

        func run(_ arguments: String..., in directory: String? = nil) throws -> WorkspaceToolCLI.Output {
            WorkspaceToolCLI.run(try WorkspaceToolCLI.parse(arguments), configuration: configuration, directory: directory ?? project.path)
        }

        /// The same command through the MCP tool.
        func refusal(ofMCPShell command: String) -> WorkspaceCommandResult {
            DockerWorkspaceCommandExecutor(configuration: configuration).run(command: command, timeoutSeconds: 30)
        }
    }

    // MARK: - Parsing

    @Test("Each form parses to one command", arguments: [
        (["exec", "--", "npm test | tail -5"], WorkspaceToolCLI.Command.exec(command: "npm test | tail -5", timeoutSeconds: nil)),
        (["exec", "--timeout", "30", "--", "ls"], .exec(command: "ls", timeoutSeconds: 30)),
        (["exec", "--timeout=30", "ls"], .exec(command: "ls", timeoutSeconds: 30)),
        (["exec", "--", "python", "-c", "print(1)"], .exec(command: "python -c 'print(1)'", timeoutSeconds: nil)),
        (["exec", "ls", "--timeout", "3"], .exec(command: "ls --timeout 3", timeoutSeconds: nil)),
        (["job", "start", "--label", "tests", "--timeout", "900", "--", "make test"],
         .jobStart(command: "make test", timeoutSeconds: 900, label: "tests", progressProbe: nil)),
        (["job", "status", "j1"], .jobStatus(jobID: "j1")),
        (["job", "tail", "j1", "--stream", "stderr", "--lines", "5"], .jobTail(jobID: "j1", stream: "stderr", lines: 5)),
        (["job", "tail", "j1"], .jobTail(jobID: "j1", stream: "stdout", lines: 120)),
        (["job", "wait", "j1", "--max-wait", "10"], .jobWait(jobID: "j1", maxWaitSeconds: 10)),
        (["job", "cancel", "j1"], .jobCancel(jobID: "j1")),
        ([], .help), (["--help"], .help)
    ])
    func parses(_ arguments: [String], expected: WorkspaceToolCLI.Command) throws {
        #expect(try WorkspaceToolCLI.parse(arguments) == expected)
    }

    @Test("A timeout too long for any job is refused, not passed on", arguments: [
        ["exec", "--timeout", "1e100", "--", "ls"], ["job", "start", "--timeout", "1e100", "--", "ls"],
        ["job", "wait", "j1", "--max-wait", "1e300"], ["exec", "--timeout", "0", "--", "ls"]
    ])
    func refusesOutOfRangeTimeouts(_ arguments: [String]) {
        #expect(throws: WorkspaceToolError.self) { try WorkspaceToolCLI.parse(arguments) }
    }

    @Test("Output without end is held at its start and its end while it runs")
    func boundedCapture() throws {
        let fixture = try Fixture(execute: "yes abcdefgh | head -c 5000000"); defer { fixture.remove() }
        let output = try fixture.run("exec", "--", "make noise")
        #expect(output.stdout.utf8.count < 2 * (1 << 20) + 200)
        #expect(output.stdout.contains("bytes of output left out"))
        // 5,000,000 bytes of nine-byte lines end with the first five bytes of a line.
        #expect(output.stdout.hasPrefix("abcdefgh\n") && output.stdout.hasSuffix("\nabcde"))
    }

    @Test("What cannot be read is a usage error with the forms that exist", arguments: [
        ["run", "ls"], ["exec"], ["exec", "--"], ["exec", "--", "  "], ["exec", "--shell", "bash", "--", "ls"], ["exec", "--timeout", "soon", "--", "ls"],
        ["exec", "--timeout", "0", "--", "ls"], ["job"], ["job", "stop", "j1"], ["job", "status"], ["job", "status", "a", "b"],
        ["job", "tail", "j1", "--stream", "both"], ["job", "tail", "j1", "--lines", "-1"]
    ])
    func usageErrors(_ arguments: [String]) {
        let output = WorkspaceToolCLI.run(arguments: arguments, environment: [:], directory: "/")
        #expect(output.exitCode == 2)
        #expect(output.stdout.isEmpty)
        #expect(output.stderr.contains("astra-workspace job start"))
    }

    @Test("Without a run's settings it says that the container is not available")
    func outsideARun() {
        let output = WorkspaceToolCLI.run(arguments: ["exec", "--", "ls"], environment: [:], directory: "/")
        #expect(output.exitCode == 1)
        #expect(output.stderr.contains("container is not available"))
    }

    @Test("Input the container would not get stops the command")
    func standardInput() throws {
        let output = WorkspaceToolCLI.run(arguments: ["exec", "--", "python -"], environment: [:], directory: "/", inputIsWaiting: true)
        #expect(output.exitCode == 2 && output.stderr.contains("standard input"))

        let pipe = Pipe()
        #expect(!WorkspaceToolInput.isWaiting(descriptor: pipe.fileHandleForReading.fileDescriptor, milliseconds: 1))
        pipe.fileHandleForWriting.write(Data("print(1)".utf8))
        #expect(WorkspaceToolInput.isWaiting(descriptor: pipe.fileHandleForReading.fileDescriptor))
        let empty = Pipe()
        try empty.fileHandleForWriting.close()
        #expect(!WorkspaceToolInput.isWaiting(descriptor: empty.fileHandleForReading.fileDescriptor))
        let null = try #require(FileHandle(forReadingAtPath: "/dev/null"))
        #expect(!WorkspaceToolInput.isWaiting(descriptor: null.fileDescriptor))
    }

    // MARK: - Running

    @Test("exec answers as the command itself would")
    func execOutput() throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        #expect(try fixture.run("exec", "--", "false") == .init(exitCode: 7, stdout: "out\n", stderr: "err\n"))
        #expect(fixture.log.contains("exec"))
        #expect(fixture.log.contains("astra-test"))
    }

    @Test("A command runs in the container folder that matches the caller's", arguments: [("sub", "/workspace/sub"), ("", "/workspace")])
    func directory(_ folder: String, expected: String) throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        _ = try fixture.run("exec", "--", "ls", in: fixture.project.appendingPathComponent(folder).path)
        #expect(fixture.log.contains("--workdir \(expected) "))
        #expect(fixture.configuration.containerDirectory(forHostDirectory: "/tmp") == "/workspace")
        #expect(fixture.configuration.containerDirectory(forHostDirectory: fixture.project.path + "-other") == "/workspace")
    }

    @Test("Recorders of concurrent requests append to one file without overwriting")
    func concurrentDiagnostics() throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        var configuration = fixture.configuration
        configuration.diagnosticsHostPath = fixture.project.appendingPathComponent("diagnostics").path
        DispatchQueue.concurrentPerform(iterations: 40) { index in
            WorkspaceToolDiagnosticsRecorder(configuration: configuration).recordTail(toolName: "t", jobID: "j\(index)", stream: "stdout", lines: 1)
        }
        let file = URL(fileURLWithPath: configuration.diagnosticsHostPath).appendingPathComponent("workspace_tool_activity.jsonl")
        let rows = try String(contentsOf: file, encoding: .utf8).split(separator: "\n")
        #expect(rows.count == 40)
        #expect(rows.allSatisfy { (try? JSONSerialization.jsonObject(with: Data($0.utf8))) != nil })
    }

    @Test("A link where the activity log goes is never followed")
    func diagnosticsFollowNoLink() throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        var configuration = fixture.configuration
        let folder = fixture.project.appendingPathComponent("diagnostics")
        configuration.diagnosticsHostPath = folder.path
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let outside = fixture.project.appendingPathComponent("outside.txt")
        try Data("kept\n".utf8).write(to: outside)
        try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("workspace_tool_activity.jsonl"), withDestinationURL: outside)
        WorkspaceToolDiagnosticsRecorder(configuration: configuration).recordTail(toolName: "t", jobID: "j", stream: "stdout", lines: 1)
        #expect(try String(contentsOf: outside, encoding: .utf8) == "kept\n")
        // Nor a linked folder.
        let linked = fixture.project.appendingPathComponent("linked")
        try FileManager.default.createSymbolicLink(at: linked, withDestinationURL: fixture.project.appendingPathComponent("elsewhere"))
        try FileManager.default.createDirectory(at: fixture.project.appendingPathComponent("elsewhere"), withIntermediateDirectories: true)
        configuration.diagnosticsHostPath = linked.path
        WorkspaceToolDiagnosticsRecorder(configuration: configuration).recordTail(toolName: "t", jobID: "j", stream: "stdout", lines: 1)
        #expect(!FileManager.default.fileExists(atPath: fixture.project.appendingPathComponent("elsewhere/workspace_tool_activity.jsonl").path))
    }

    @Test("The most specific host folder decides where a command runs")
    func mostSpecificMount() throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        let api = fixture.project.appendingPathComponent("packages/api")
        try FileManager.default.createDirectory(at: api, withIntermediateDirectories: true)
        var configuration = fixture.configuration
        configuration.mounts = [
            WorkspaceDockerMount(hostPath: fixture.project.path, containerPath: "/workspace", access: "rw", role: "project"),
            WorkspaceDockerMount(hostPath: api.path, containerPath: "/workspace/a", access: "rw", role: "project")
        ]
        #expect(configuration.containerDirectory(forHostDirectory: api.path) == "/workspace/a")
        #expect(configuration.containerDirectory(forHostDirectory: api.appendingPathComponent("src").path) == "/workspace/a/src")
        #expect(configuration.containerDirectory(forHostDirectory: fixture.project.appendingPathComponent("packages").path) == "/workspace/packages")
    }

    @Test("A path on the Mac becomes the container's own")
    func pathMapping() throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        _ = try fixture.run("exec", "--", "cat \(fixture.project.path)/a.txt")
        #expect(fixture.log.contains("cat /workspace/a.txt"))
    }

    @Test("What the MCP tool refuses, this refuses, and names what the caller can type", arguments: [
        "dbt build --select +death", "gh pr list", "cat /Users/someone/secret.txt"
    ])
    func sameRefusals(_ command: String) throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        let tool = fixture.refusal(ofMCPShell: command)
        let output = try fixture.run("exec", "--", command)
        #expect(tool.exitCode != 0 && output.exitCode == tool.exitCode)
        #expect(!output.stderr.isEmpty)
        #expect(!output.stderr.contains("workspace_shell") && !output.stderr.contains("workspace_job_"))
        #expect(!fixture.log.contains("exec "))
    }

    @Test("A long command is sent to a job")
    func longCommand() throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        let output = try fixture.run("exec", "--", "dbt build")
        #expect(output.stderr.contains("astra-workspace job start"))
    }

    @Test("A command that takes too long is stopped, and the caller is told")
    func timeout() throws {
        let fixture = try Fixture(execute: "exec sleep 30"); defer { fixture.remove() }
        let output = try fixture.run("exec", "--timeout", "1", "--", "ls")
        #expect(output.exitCode == 124)
        #expect(output.stderr.contains("stopped after 1 seconds"))
    }

    @Test("Job answers keep the lines ASTRA follows a job by, and a failed job fails the command")
    func jobs() {
        final class Jobs: WorkspaceJobManaging {
            var status: WorkspaceManagedJobStatus = .running
            func record(_ id: String) -> WorkspaceManagedJobRecord {
                WorkspaceManagedJobRecord(
                    jobID: id, command: "make test", label: "tests", progressProbe: nil, runtime: "docker", status: status,
                    createdAt: .distantPast, startedAt: nil, updatedAt: .distantPast, stdoutLogPath: "/o", stderrLogPath: "/e",
                    heartbeatPath: "/h", resultPath: "/r"
                )
            }
            func start(command: String, timeoutSeconds: TimeInterval?, label: String?, progressProbe: String?) -> WorkspaceManagedJobRecord { record("j1") }
            func status(jobID: String) -> WorkspaceManagedJobRecord { record(jobID) }
            func tail(jobID: String, stream: String, lines: Int) -> WorkspaceManagedJobTail { .init(jobID: jobID, stream: stream, text: "line") }
            func cancel(jobID: String) -> WorkspaceManagedJobRecord { record(jobID) }
            func wait(jobID: String, timeoutSeconds: TimeInterval) -> WorkspaceManagedJobRecord { record(jobID) }
        }
        final class Unused: WorkspaceCommandExecutor {
            func run(command: String, timeoutSeconds: TimeInterval) -> WorkspaceCommandResult { fatalError("a job does not run here") }
        }
        let jobs = Jobs()
        func run(_ command: WorkspaceToolCLI.Command) -> WorkspaceToolCLI.Output {
            WorkspaceToolCLI.run(command, executor: Unused(), jobManager: jobs, recorder: nil)
        }
        let started = run(.jobStart(command: "make test", timeoutSeconds: nil, label: "tests", progressProbe: nil))
        #expect(started.exitCode == 0)
        #expect(started.stdout.contains("job_id: j1") && started.stdout.contains("status: running"))
        #expect(run(.jobTail(jobID: "j1", stream: "stdout", lines: 5)).stdout.contains("line"))
        jobs.status = .failed
        #expect(run(.jobWait(jobID: "j1", maxWaitSeconds: 1)).exitCode == 1)
        jobs.status = .cancelled
        #expect(run(.jobCancel(jobID: "j1")).exitCode == 0)
    }

    // MARK: - The relay's messages

    @Test("A request ASTRA answers gives what the command itself would")
    func relayAnswer() throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        let line = WorkspaceCommandRelay.answer(arguments: ["exec", "--", "ls"], directory: fixture.project.path, configuration: fixture.configuration)
        let reply = try JSONDecoder().decode(WorkspaceCommandRelay.Reply.self, from: Data(line.utf8))
        #expect(reply.exitCode == 7 && reply.stdout == Data("out\n".utf8) && reply.stderr == Data("err\n".utf8))

        let unreadable = WorkspaceCommandRelay.answer(arguments: ["nope"], directory: fixture.project.path, configuration: fixture.configuration)
        #expect(try JSONDecoder().decode(WorkspaceCommandRelay.Reply.self, from: Data(unreadable.utf8)).exitCode == 1)
    }

    @Test("Very long output keeps its start and its end")
    func longOutput() {
        let text = "START" + String(repeating: "x", count: 5_000) + "END"
        let short = String(decoding: WorkspaceCommandRelay.shortened(text, limit: 1_000), as: UTF8.self)
        #expect(short.hasPrefix("START") && short.hasSuffix("END") && short.contains("bytes left out"))
        #expect(short.count < 1_300)
        #expect(WorkspaceCommandRelay.shortened("short") == Data("short".utf8))
    }

    @Test("The container's tools are the programs on its PATH")
    func containerTools() throws {
        let fixture = try Fixture(execute: "printf 'npm\\nnode\\n'"); defer { fixture.remove() }
        #expect(DockerWorkspaceCommandExecutor(configuration: fixture.configuration).containerTools() == ["npm", "node"])
        let gone = try Fixture(execute: "exit 1"); defer { gone.remove() }
        #expect(DockerWorkspaceCommandExecutor(configuration: gone.configuration).containerTools().isEmpty)
    }
}
