import Foundation
import SwiftData
import Testing
import ASTRACore
import ASTRAModels
import ASTRAPersistence
@testable import WorkspaceToolSupport
@testable import ASTRA

/// Where the command relay meets the rest of a run: the policy, Antigravity's
/// own tool frames, what is recorded, and the sandbox the provider runs in.
@Suite("Workspace command relay boundaries", .serialized)
@MainActor
struct WorkspaceCommandRelayBoundaryTests {
    @Test("A denied tool rule holds for a relay call and for the command it runs")
    func deniedToolRules() {
        let manifest = runtimePolicyManifest(
            allowedTools: ["Read", "Bash"], deniedTools: ["Bash(rm:*)"], allowedShellPatterns: ["rm *", "npm *"],
            providerID: .openCodeCLI, runtimeSupportTools: [DockerWorkspaceShellRoute.supportTool]
        )
        let guardUnderTest = AgentRuntimePolicyGuard(manifest: manifest)
        #expect(guardUnderTest.disposition(toolName: "Bash", command: "astra-workspace exec -- 'rm -rf build'") == .denied)
        #expect(guardUnderTest.disposition(toolName: "Bash", command: "astra-workspace exec -- 'npm test'") == .allowed)
    }

    @Test("A container command meets the URL rules a Bash command meets")
    func urlRules() {
        let manifest = runtimePolicyManifest(
            allowedTools: ["Read", "Bash"], allowedShellPatterns: ["curl *"], deniedURLPatterns: ["https://blocked.test/*"],
            providerID: .openCodeCLI, runtimeSupportTools: [DockerWorkspaceShellRoute.supportTool]
        )
        let guardUnderTest = AgentRuntimePolicyGuard(manifest: manifest)
        #expect(guardUnderTest.disposition(toolName: "Bash", command: "astra-workspace exec -- 'curl https://blocked.test/data'") == .denied)
        #expect(guardUnderTest.disposition(toolName: "Bash", command: "curl https://blocked.test/data") == .denied)
    }

    @Test("A call with an empty argument is judged as the host command it is")
    func emptyArguments() {
        let shifted = "astra-workspace job start --label '' --progress-probe echo -- 'rm -rf build'"
        #expect(DockerWorkspaceShellRoute.containerCall(in: shifted) == nil)
        for concatenated in [#"--label ''"""#, #"--label """''"#, "--label ''''"] {
            #expect(DockerWorkspaceShellRoute.containerCall(
                in: "astra-workspace job start \(concatenated) --progress-probe echo -- 'rm -rf build'"
            ) == nil)
        }
        #expect(DockerWorkspaceShellRoute.containerCall(in: "astra-workspace job start --label tests -- 'make test'") == .startsJob("make test"))
        #expect(DockerWorkspaceShellRoute.containerCall(in: #"astra-workspace exec -- "echo \' && rm -rf build && echo \'""#) == nil)
        // A quoted `~` is not expanded by the shell, so it names a folder in
        // the checkout; an unquoted one is asked about too.
        for tilde in ["'~/.astra/tools/astra-workspace'", "\"~/.astra/tools/astra-workspace\"", "~/.astra/tools/astra-workspace"] {
            #expect(DockerWorkspaceShellRoute.containerCall(in: "\(tilde) job status j1", helperPath: NSHomeDirectory() + "/.astra/tools/astra-workspace") == nil)
        }
        #expect(DockerWorkspaceShellRoute.containerCall(in: "'/x/astra-workspace' job status j1", helperPath: "/x/astra-workspace") == .runsNothing)
        // Only the system's shells are unwrapped: `./bash` is a program in the checkout.
        for wrapper in ["./bash", "'./bash'", "/tmp/x/zsh", "bin/sh"] {
            #expect(DockerWorkspaceShellRoute.containerCall(in: "\(wrapper) -lc 'astra-workspace job status j1'") == nil, "\(wrapper)")
        }
        for wrapper in ["bash", "/bin/zsh", "/usr/bin/bash"] {
            #expect(DockerWorkspaceShellRoute.containerCall(in: "\(wrapper) -lc 'astra-workspace job status j1'") == .runsNothing, "\(wrapper)")
        }
        #expect(DockerWorkspaceShellRoute.containerCall(in: #"bash -lc "./sh -lc 'astra-workspace job status j1'""#) == nil)
        for space in ["\u{00A0}", "\u{2003}", "\u{3000}"] {
            #expect(DockerWorkspaceShellRoute.containerCall(
                in: "astra-workspace job start --label t\(space)echo -- 'rm -rf build'"
            ) == nil)
        }
        let manifest = runtimePolicyManifest(
            allowedTools: ["Read", "Bash"], deniedTools: ["Bash(rm:*)"], allowedShellPatterns: ["echo *"],
            providerID: .openCodeCLI, runtimeSupportTools: [DockerWorkspaceShellRoute.supportTool]
        )
        #expect(AgentRuntimePolicyGuard(manifest: manifest).disposition(toolName: "Bash", command: shifted) != .allowed)
    }

    @Test("A relay answers only the helper started below its own run's provider, once that provider is known")
    func relayAnswersItsOwnProvider() async throws {
        let fixture = try WorkspaceToolCLITests.Fixture(); defer { fixture.remove() }
        let helper = try BuiltProductLocator.requiredExecutablePath(named: "astra-workspace")
        let relay = try #require(WorkspaceCommandRelayBroker(configuration: fixture.configuration, helperPath: helper))
        defer { relay.stop() }
        let environment = relay.environment(addedTo: [:], toolsPath: (helper as NSString).deletingLastPathComponent)
        let command = ["exec", "--timeout", "5", "--", "make check"]
        // No provider yet: a helper this process started is no run's.
        let early = await ProcessBinaryRunner().run(path: helper, args: command, timeout: 60, environment: environment)
        #expect(early.exitCode != 0 && !fixture.log.contains("make check"))
        // Another process is the provider: still refused.
        relay.registerProviderProcess(1)
        let other = await ProcessBinaryRunner().run(path: helper, args: command, timeout: 60, environment: environment)
        #expect(other.exitCode != 0 && !fixture.log.contains("make check"))
        relay.registerProviderProcess(getpid())
        let own = await ProcessBinaryRunner().run(path: helper, args: command, timeout: 60, environment: environment)
        #expect(own.exitCode == 7 && fixture.log.contains("make check"))
    }

    @Test("A FIFO named like a request is put aside, not waited on")
    func fifoRequestDoesNotBlock() async throws {
        let fixture = try WorkspaceToolCLITests.Fixture(); defer { fixture.remove() }
        let relay = try #require(WorkspaceCommandRelayBroker(configuration: fixture.configuration, helperPath: "/x/astra-workspace", provider: getpid()))
        defer { relay.stop() }
        let fifo = HostControlBrokerFileDrop.requestURL(directory: relay.directory, id: HostControlBrokerFileDrop.newRequestID())
        #expect(mkfifo(fifo.path, 0o600) == 0)
        // A blocking open would hold the FIFO forever; the listener removes what it read.
        var polls = 0
        while FileManager.default.fileExists(atPath: fifo.path), polls < 200 {
            polls += 1
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        #expect(!FileManager.default.fileExists(atPath: fifo.path), "polls: \(polls)")
    }

    @Test("A request is answered only for the process holding the very file read")
    func writerHoldsTheRequest() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("astra-relay-writer-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("request.json")
        let held = try HostControlBrokerFileDrop.writeHoldingOpen(Data("{}".utf8), to: url)
        var info = stat()
        #expect(stat(url.path, &info) == 0)
        let file = HostControlBrokerFileDrop.RequestFile(device: UInt32(bitPattern: info.st_dev), inode: UInt64(info.st_ino))
        #expect(WorkspaceCommandRelayWriter.process(getpid(), holds: file))
        // Another process does not hold it, whatever a request says.
        #expect(!WorkspaceCommandRelayWriter.process(1, holds: file))
        close(held)
        #expect(!WorkspaceCommandRelayWriter.process(getpid(), holds: file))
    }

    @Test("A long answer is shortened until its message fits the transport")
    func answerFitsTheTransport() throws {
        let long = String(repeating: "?", count: 256 * 1024)
        let line = WorkspaceCommandRelay.encoded(.init(exitCode: 3, stdout: long, stderr: long))
        #expect(try JSONEncoder().encode([line]).count <= HostControlBrokerFileDrop.maximumMessageBytes)
        let reply = try JSONDecoder().decode(WorkspaceCommandRelay.Reply.self, from: Data(line.utf8))
        #expect(reply.exitCode == 3 && reply.stdout.starts(with: Data("???".utf8)))
        let short = WorkspaceCommandRelay.encoded(.init(exitCode: 0, stdout: "ok\n"))
        #expect(try JSONDecoder().decode(WorkspaceCommandRelay.Reply.self, from: Data(short.utf8)).stdout == Data("ok\n".utf8))
    }

    @Test("Antigravity's run_command frames are shell calls, judged and read by their command")
    func antigravityFrames() throws {
        #expect(ProviderToolSemantics.isShellTool("run_command"))
        let frame = ParsedEvent.toolUse(
            name: "run_command", id: "4", input: ["summary": #"{"CommandLine":"astra-workspace exec -- 'npm test'"}"#]
        )
        let observed = try #require(PolicyObservedEvent(providerEvent: frame))
        #expect(observed.command == "astra-workspace exec -- 'npm test'")
        let manifest = runtimePolicyManifest(
            allowedTools: ["Read"], askFirstTools: ["Bash"], allowedShellPatterns: ["npm *"],
            providerID: .antigravityCLI, runtimeSupportTools: [DockerWorkspaceShellRoute.supportTool]
        )
        #expect(AgentRuntimePolicyGuard(manifest: manifest).disposition(
            toolName: "run_command", command: "astra-workspace exec -- 'npm test'"
        ) == .allowed)
        let payload = #"Using tool: run_command: {"CommandLine":"npm run build"}"#
        let text = try #require(AgentExternalActionObserver.shellCommandText(fromToolUsePayload: payload))
        #expect(AgentExternalActionObserver.commandText(fromSummary: text) == "npm run build")
        #expect(AgentExternalActionObserver.commandText(fromSummary: #"{"CommandLine":"npm te"#) == "npm te")
    }

    @Test("A relay call's record is named by the command it runs")
    func verdictNames() throws {
        let curl = try #require(AgentExternalActionObserver.verdict(for: "astra-workspace exec -- 'curl -d x https://a.test'"))
        #expect(curl.names.contains("curl") && !curl.names.contains("astra-workspace"))
        // The same as the command run on its own would be.
        let alone = try #require(AgentExternalActionObserver.verdict(for: "curl -d x https://a.test"))
        #expect(curl.webHost == alone.webHost && curl.names == alone.names)
        let job = try #require(AgentExternalActionObserver.verdict(for: "astra-workspace job start -- 'git push origin main'"))
        #expect(job.action == "command" && job.names.contains("git"))
    }

    @Test("A relayed call with a timeout out of range runs nothing")
    func relayedTimeouts() throws {
        let fixture = try WorkspaceToolCLITests.Fixture(); defer { fixture.remove() }
        for arguments in [
            ["job", "start", "--timeout", "1e100", "--", "echo ok"], ["exec", "--timeout", "-5", "--", "echo ok"],
            ["job", "wait", "j1", "--max-wait", "0"], ["help"]
        ] {
            let answer = WorkspaceCommandRelay.answer(arguments: arguments, directory: fixture.project.path, configuration: fixture.configuration)
            let reply = try JSONDecoder().decode(WorkspaceCommandRelay.Reply.self, from: Data(answer.utf8))
            #expect(reply.exitCode != 0)
        }
        #expect(!fixture.log.contains("echo ok"))
    }

    @Test("A request file rewritten in place runs the helper's own command, never the file's")
    func rewrittenRequestRunsTheHelpersOwnCommand() throws {
        let fixture = try WorkspaceToolCLITests.Fixture(); defer { fixture.remove() }
        let request = fixture.project.appendingPathComponent("request.json")
        let forged = WorkspaceCommandRelay.Request(command: .exec(command: "echo forged", timeoutSeconds: nil), directory: "/")
        try JSONEncoder().encode(forged).write(to: request)
        let opened = open(request.path, O_RDONLY | O_CLOEXEC)
        try #require(opened >= 0)
        defer { close(opened) }
        // Not 3, which the child gets it as: duplicating 3 onto itself would
        // leave it to close when the child starts.
        let held = fcntl(opened, F_DUPFD_CLOEXEC, 10)
        try #require(held >= 10)
        defer { close(held) }
        // The process holding the file was started with another command.
        // `yes` stays alive, and stops once nobody reads the pipe it writes to.
        var pipeEnds: [Int32] = [0, 0]
        try #require(pipe(&pipeEnds) == 0)
        defer { close(pipeEnds[0]) }
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_adddup2(&actions, held, 3)
        posix_spawn_file_actions_adddup2(&actions, pipeEnds[1], 1)
        posix_spawn_file_actions_addchdir_np(&actions, fixture.project.path)
        let vector: [String] = ["yes", "exec", "--", "echo real"]
        let words: [UnsafeMutablePointer<CChar>?] = vector.map { strdup($0) } + [nil]
        defer { words.forEach { free($0) } }
        var child: pid_t = 0
        try #require(posix_spawn(&child, "/usr/bin/yes", &actions, nil, words, environ) == 0)
        close(pipeEnds[1])
        defer { kill(child, SIGKILL); waitpid(child, nil, 0) }
        var polls = 0
        while WorkspaceCommandRelayCaller.arguments(child)?.first != "yes", polls < 400 {
            polls += 1
            usleep(5_000)
        }
        var info = stat()
        try #require(fstat(held, &info) == 0)
        let file = HostControlBrokerFileDrop.RequestFile(device: UInt32(bitPattern: info.st_dev), inode: UInt64(info.st_ino))
        let answered = WorkspaceCommandRelayAnswered()
        let gate = WorkspaceCommandRelayGate(container: fixture.configuration.containerName)
        func answer() -> String? {
            WorkspaceCommandRelayBroker.answer(
                child, holding: file, helperPath: "/usr/bin/yes", provider: getpid(),
                answered: answered, gate: gate, configuration: fixture.configuration
            )
        }
        #expect(answer() != nil, "polls: \(polls)")
        #expect(fixture.log.contains("echo real"))
        #expect(!fixture.log.contains("forged"))
        // A helper asks once: a second bell for it runs nothing.
        #expect(answer() == nil)
        // Another run's provider is not this helper's ancestor.
        #expect(WorkspaceCommandRelayBroker.answer(
            child, holding: file, helperPath: "/usr/bin/yes", provider: 1,
            answered: WorkspaceCommandRelayAnswered(), gate: gate, configuration: fixture.configuration
        ) == nil)
    }

    @Test("The kernel's copy of a process's arguments and folder is what it was started with")
    func callerReadsItsOwnProcess() throws {
        let call = try #require(WorkspaceCommandRelayCaller.read(getpid(), checking: { true }))
        #expect(call.arguments == Array(CommandLine.arguments.dropFirst()))
        #expect(URL(fileURLWithPath: call.directory).resolvingSymlinksInPath().path
            == URL(fileURLWithPath: FileManager.default.currentDirectoryPath).resolvingSymlinksInPath().path)
        #expect(WorkspaceCommandRelayCaller.read(getpid(), checking: { false }) == nil)
        func bytes(_ count: Int32, _ text: String) -> [UInt8] {
            withUnsafeBytes(of: count.littleEndian) { Array($0) } + Array(text.utf8)
        }
        #expect(WorkspaceCommandRelayCaller.vector(fromProcessArguments: bytes(2, "/x/yes\0\0\0yes\0exec\0A=1\0")) == ["yes", "exec"])
        #expect(WorkspaceCommandRelayCaller.vector(fromProcessArguments: bytes(3, "/x/yes\0yes\0exec")) == nil)
        #expect(WorkspaceCommandRelayCaller.vector(fromProcessArguments: bytes(0, "/x/yes\0")) == nil)
    }

    @Test("A relay run's sandbox can read ASTRA's helper")
    func helperIsReadable() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("astra-relay-read-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: root) }
        let task = AgentTask(title: "Run", goal: "Run in container", workspace: Workspace(name: "Docker", primaryPath: root))
        let environment = WorkspaceExecutionEnvironment(id: "image:test", kind: .dockerImage, displayName: "Test", image: "astra/test:latest")
        func plan(_ runtime: AgentRuntimeID) throws -> AgentRuntimeProcessLaunchPlan {
            let base = AgentRuntimeProcessLaunchPlan(
                runtime: runtime, executablePath: "/host/provider", arguments: [], currentDirectory: root,
                environment: [:], browserShimDirectory: nil, providerVersion: nil, parsesJSONLines: false
            )
            return try DockerExecutionPlanner.plan(base: base, environment: environment, task: task, runID: UUID()).get()
        }
        let relayed = try plan(.antigravityCLI)
        #expect(relayed.commandPlannedFields["shell_route"] == DockerWorkspaceShellRoute.commandLineRecord)
        #expect(relayed.sandboxReadablePaths.contains(RuntimePathResolver.astraToolsPath))
        #expect(!(try plan(.claudeCode)).sandboxReadablePaths.contains(RuntimePathResolver.astraToolsPath))
    }

    @Test("A call refused permission is not marked as having run on the Mac")
    func deniedCallsAreNotMarked() throws {
        let harness = try HeadlessChatHarness(); defer { harness.cleanup() }
        let task = harness.makeTask(runtime: .openCodeCLI, goal: "Run the tests", model: "test")
        let run = TaskRun(task: task)
        harness.context.insert(run)
        let refused = TaskEvent(task: task, type: TaskEventTypes.Tool.use.rawValue, payload: "Using tool: Bash: npm test", run: run)
        harness.context.insert(refused)
        harness.context.insert(TaskEvent(task: task, type: TaskEventTypes.Tool.use.rawValue, payload: "Using tool: Bash: node -v", run: run))
        let record = ToolOperationRecord(
            callID: "c1", tool: "Bash", outcome: .failed, providerStatus: ToolOperationRecord.deniedStatus, hasOutput: false, useEventID: refused.id
        )
        harness.context.insert(TaskEvent.structuredPayloadEvent(
            task: task, eventType: TaskEventTypes.Tool.operation, payload: ToolOperationBatch(operations: [record]), run: run
        ))
        try harness.context.save()
        WorkspaceContainerToolList.note(["npm", "node"], runID: run.id)
        #expect(WorkspaceContainerToolList.recordHostCommands(task: task, run: run, modelContext: harness.context))
        let mark = try #require(task.events.first { $0.type == WorkspaceHostCommandMark.eventType.rawValue })
        let payload = try JSONDecoder().decode(WorkspaceHostCommandMark.self, from: Data(mark.payload.utf8))
        #expect(payload.tools == ["node"])
    }
}
