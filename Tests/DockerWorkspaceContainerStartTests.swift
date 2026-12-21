import Foundation
import Testing
@testable import WorkspaceToolSupport

/// The workspace container has to come up the same way for any image: one
/// whose entry point is an application, one that keeps its tools outside the
/// standard directories, and one that has no shell at all.
@Suite("Docker workspace container start", .serialized)
struct DockerWorkspaceContainerStartTests {
    private func configuration(
        docker: String = "docker",
        image: String = "golang:1.23",
        containerEnvironment: [String: String] = [:],
        projectEnvironment: [String: String] = [:],
        dockerClientConfigPath: String? = nil,
        dockerHost: String? = nil
    ) -> WorkspaceToolConfiguration {
        WorkspaceToolConfiguration(
            dockerExecutable: docker,
            image: image,
            containerName: "astra-test",
            workdir: "/workspace",
            network: "bridge",
            taskID: "task-1",
            runID: "run-1",
            mounts: [
                WorkspaceDockerMount(hostPath: "/Users/me/project", containerPath: "/workspace", access: "rw", role: "workspace")
            ],
            containerEnvironment: containerEnvironment,
            projectEnvironment: projectEnvironment,
            dockerClientConfigPath: dockerClientConfigPath,
            dockerHost: dockerHost
        )
    }

    @Test("The image's entry point is replaced and an init process owns PID 1")
    func startReplacesEntryPointAndUsesInit() {
        let arguments = DockerWorkspaceContainerStart.arguments(configuration: configuration(), imagePATH: nil)

        // `-i` keeps the input open that an image without `sleep` waits on.
        #expect(Array(arguments.prefix(4)) == ["run", "--rm", "-d", "-i"])
        #expect(Array(arguments.suffix(6)) == [
            "--init", "--entrypoint", "sh", "golang:1.23", "-c", DockerWorkspaceContainerStart.keepAliveScript
        ])
        // Everything after the image is an argument to the shell, never to the
        // image's own program.
        let imageIndex = arguments.firstIndex(of: "golang:1.23")
        #expect(imageIndex.map { Array(arguments[($0 + 1)...]) } == ["-c", DockerWorkspaceContainerStart.keepAliveScript])
        #expect(arguments.firstIndex(of: "--entrypoint").map { arguments[$0 + 1] } == "sh")
        #expect(arguments.contains("--init"))
        #expect(DockerWorkspaceContainerStart.keepAliveScript.contains("|| exit 1"))
    }

    @Test("The image's own PATH is kept, between ASTRA's project directories and the standard ones")
    func imagePATHIsKept() {
        let goPATH = "/go/bin:/usr/local/go/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
        let arguments = DockerWorkspaceContainerStart.arguments(configuration: configuration(), imagePATH: goPATH)
        let parts = arguments.first { $0.hasPrefix("PATH=") }.map {
            $0.dropFirst("PATH=".count).split(separator: ":").map(String.init)
        }

        #expect(parts?.contains("/usr/local/go/bin") == true)
        #expect(parts?.contains("/go/bin") == true)
        #expect(parts?.first?.hasSuffix("/.venv/bin") == true)
        #expect(parts.map { Set($0).count } == parts?.count)
        // Project directories come before the image's, the image's order is kept.
        let project = parts?.firstIndex(of: "/app/venv/bin") ?? Int.max
        let go = parts?.firstIndex(of: "/go/bin") ?? Int.min
        let goRoot = parts?.firstIndex(of: "/usr/local/go/bin") ?? Int.min
        let usrBin = parts?.firstIndex(of: "/usr/bin") ?? Int.min
        #expect(project < go)
        #expect(go < goRoot)
        #expect(goRoot < usrBin)
    }

    @Test("Without an image PATH ASTRA's default is used, and a PATH the launch set is never merged")
    func defaultAndExplicitPATH() {
        let defaulted = configuration()
        #expect(defaulted.usesDefaultContainerPATH)
        #expect(DockerWorkspaceContainerStart.mergedPATH(astraPATH: "/a:/usr/bin", imagePATH: nil) == "/a:/usr/bin")
        #expect(DockerWorkspaceContainerStart.mergedPATH(astraPATH: "/a:/usr/bin", imagePATH: " ") == "/a:/usr/bin")
        #expect(DockerWorkspaceContainerStart.mergedPATH(astraPATH: "/a:/usr/bin:/bin", imagePATH: "/opt/conda/bin:/usr/bin")
            == "/a:/opt/conda/bin:/usr/bin:/bin")

        let explicit = configuration(containerEnvironment: ["PATH": "/custom/bin"])
        #expect(!explicit.usesDefaultContainerPATH)
        let arguments = DockerWorkspaceContainerStart.arguments(configuration: explicit, imagePATH: "/opt/conda/bin")
        #expect(arguments.contains("PATH=/custom/bin"))
    }

    @Test("The image PATH is read from Docker's environment lines")
    func imagePATHIsParsed() {
        let lines = "LANG=C.UTF-8\nPATH=/usr/local/cargo/bin:/usr/bin\nRUSTUP_HOME=/usr/local/rustup\n"
        #expect(DockerWorkspaceContainerStart.imagePATH(fromEnvironmentLines: lines) == "/usr/local/cargo/bin:/usr/bin")
        #expect(DockerWorkspaceContainerStart.imagePATH(fromEnvironmentLines: "LANG=C\nMYPATH=/x\n") == nil)
        #expect(DockerWorkspaceContainerStart.imagePATH(fromEnvironmentLines: "PATH=\n") == nil)
        #expect(DockerWorkspaceContainerStart.imagePATH(fromEnvironmentLines: "") == nil)
    }

    @Test("Only a missing shell is rewritten; any other start failure keeps Docker's words")
    func missingShellIsNamed() {
        let noShell = "docker: Error response from daemon: failed to create task for container: failed to create shim task: OCI runtime create failed: runc create failed: unable to start container process: error during container init: exec: \"sh\": executable file not found in $PATH: unknown."
        let message = DockerWorkspaceContainerStart.failureMessage(stderr: noShell, image: "gcr.io/distroless/static")

        #expect(message?.contains("gcr.io/distroless/static") == true)
        #expect(message?.contains("no shell") == true)
        #expect(DockerWorkspaceContainerStart.failureMessage(
            stderr: "docker: Error response from daemon: pull access denied for x", image: "x"
        ) == nil)
        #expect(DockerWorkspaceContainerStart.failureMessage(
            stderr: "exec: \"python\": executable file not found in $PATH", image: "x"
        ) == nil)
        #expect(DockerWorkspaceContainerStart.failureMessage(stderr: "", image: "x") == nil)
    }

    @Test("The executor asks the image for its PATH, starts it with a shell entry point, and uses the checked endpoint")
    func executorStartsAnyImageOnTheCheckedEndpoint() throws {
        let fixture = try FakeDocker(runBehavior: "echo container-id; exit 0")
        defer { fixture.remove() }
        let executor = DockerWorkspaceCommandExecutor(configuration: configuration(
            docker: fixture.docker.path,
            dockerClientConfigPath: fixture.root.appendingPathComponent("docker-client").path,
            dockerHost: "unix:///Users/me/.colima/default/docker.sock"
        ))

        let result = executor.run(command: "go version", timeoutSeconds: 5)
        executor.cleanup()

        #expect(result.exitCode == 0)
        let log = try fixture.logLines()
        #expect(log.contains("image inspect --format {{range .Config.Env}}{{println .}}{{end}} golang:1.23"))
        let run = try #require(log.first { $0.hasPrefix("run --rm -d -i --name astra-test") })
        #expect(run.hasSuffix("--init --entrypoint sh golang:1.23 -c \(DockerWorkspaceContainerStart.keepAliveScript)"))
        #expect(run.contains(":/go/bin:/usr/local/go/bin:"))
        #expect(log.contains("exec -i --workdir /workspace astra-test sh -c go version"))
        #expect(log.contains("stop astra-test"))
        // Every Docker call, not only the start, goes to the endpoint ASTRA checked.
        let hosts = log.filter { $0.hasPrefix("host=") }
        #expect(!hosts.isEmpty)
        #expect(hosts.allSatisfy { $0 == "host=unix:///Users/me/.colima/default/docker.sock" })
    }

    @Test("A start Docker refuses for want of a shell is reported as that")
    func executorReportsRefusedStart() throws {
        let fixture = try FakeDocker(
            runBehavior: #"echo 'docker: Error response from daemon: exec: "sh": executable file not found in $PATH: unknown.' >&2; exit 127"#
        )
        defer { fixture.remove() }
        let executor = DockerWorkspaceCommandExecutor(configuration: configuration(
            docker: fixture.docker.path,
            image: "gcr.io/distroless/static",
            dockerClientConfigPath: fixture.root.appendingPathComponent("docker-client").path
        ))

        let result = executor.run(command: "ls", timeoutSeconds: 5)
        executor.cleanup()

        #expect(result.exitCode == 127)
        #expect(result.stderr.contains("has no shell"))
        #expect(result.stderr.contains("gcr.io/distroless/static"))
        let log = try fixture.logLines()
        #expect(!log.contains { $0.hasPrefix("exec ") })
        // Nothing started, so there is nothing to stop.
        #expect(!log.contains { $0.hasPrefix("stop ") })
    }
}

extension DockerWorkspaceContainerStartTests {
    @Test("The tool talks only to a Docker on this Mac")
    func onlyLocalEndpointsAreUsed() throws {
        let local = "unix:///Users/me/.colima/default/docker.sock"
        let remote = "tcp://10.0.0.5:2375"
        #expect(DockerWorkspaceContainerStart.localEndpoint(in: ["ASTRA_WORKSPACE_DOCKER_HOST": local, "DOCKER_HOST": remote]) == local)
        #expect(DockerWorkspaceContainerStart.localEndpoint(in: ["ASTRA_WORKSPACE_DOCKER_HOST": remote, "DOCKER_HOST": remote]) == nil)
        #expect(DockerWorkspaceContainerStart.localEndpoint(in: ["DOCKER_HOST": "ssh://me@box"]) == nil)
        #expect(DockerWorkspaceContainerStart.localEndpoint(in: ["DOCKER_HOST": local]) == local)
        #expect(DockerWorkspaceContainerStart.localEndpoint(in: [:]) == nil)

        // With none, the calls carry an empty value over whatever was inherited.
        let fixture = try FakeDocker(runBehavior: "echo container-id; exit 0")
        defer { fixture.remove() }
        let executor = DockerWorkspaceCommandExecutor(configuration: configuration(
            docker: fixture.docker.path,
            dockerClientConfigPath: fixture.root.appendingPathComponent("docker-client").path
        ))
        _ = executor.run(command: "ls", timeoutSeconds: 5)
        executor.cleanup()
        let hosts = try fixture.logLines().filter { $0.hasPrefix("host=") }
        #expect(!hosts.isEmpty)
        #expect(hosts.allSatisfy { $0 == "host=" })
    }

    @Test("When Docker does not answer, the command's output stands and the container is still stopped")
    func anUnansweredCheckIsNotALostContainer() throws {
        let fixture = try FakeDocker(
            runBehavior: "echo container-id; exit 0",
            execBehavior: "echo 'postgres is not running' >&2; exit 3",
            inspectBehavior: "echo 'Cannot connect to the Docker daemon' >&2; exit 1"
        )
        defer { fixture.remove() }
        let executor = DockerWorkspaceCommandExecutor(configuration: configuration(
            docker: fixture.docker.path,
            dockerClientConfigPath: fixture.root.appendingPathComponent("docker-client").path
        ))

        let result = executor.run(command: "service postgres status", timeoutSeconds: 5)
        executor.cleanup()

        #expect(result.stderr.contains("postgres is not running"))
        let log = try fixture.logLines()
        #expect(log.contains("stop astra-test"))
    }

    @Test("A shell the container runtime could not find is recognized in the command's output")
    func refusedShellIsRecognized() {
        let docker = #"OCI runtime exec failed: exec failed: unable to start container process: exec: "sh": executable file not found in $PATH"#
        let crun = "Error: crun: executable file `sh` not found in $PATH: No such file or directory: OCI runtime attempted to invoke a command that was not found"
        #expect(DockerWorkspaceContainerStart.reportsRefusedShell(docker))
        #expect(DockerWorkspaceContainerStart.reportsRefusedShell(crun))
        #expect(!DockerWorkspaceContainerStart.reportsRefusedShell(#"exec: "sh": executable file not found in $PATH"#))
    }

    @Test("Docker confirms a missing shell before it replaces what the command printed", arguments: [true, false])
    func refusedShellIsConfirmed(imageHasShell: Bool) throws {
        let refusal = #"OCI runtime exec failed: exec: "sh": executable file not found in $PATH"#
        let fixture = try FakeDocker(
            runBehavior: "echo container-id; exit 0",
            execBehavior: "echo '\(refusal)' >&2; echo '3 tests failed' >&2; exit 1",
            probeBehavior: imageHasShell ? "exit 0" : "echo 'docker: \(refusal)' >&2; exit 127"
        )
        defer { fixture.remove() }
        let executor = DockerWorkspaceCommandExecutor(configuration: configuration(
            docker: fixture.docker.path,
            dockerClientConfigPath: fixture.root.appendingPathComponent("docker-client").path
        ))

        let result = executor.run(command: "node check.js", timeoutSeconds: 5)

        #expect(result.exitCode == 1)
        #expect(result.stderr.contains("3 tests failed") == imageHasShell)
        #expect(result.stderr.contains("has no shell") == !imageHasShell)
    }

    /// What real Docker does with an init process at PID 1: the detached start
    /// succeeds, the container dies at once, and the command finds nothing.
    @Test("An image with no shell fails the first command with the reason, and nothing is left to stop")
    func executorExplainsAContainerThatNeverCameUp() throws {
        let fixture = try FakeDocker(
            runBehavior: "echo container-id; exit 0",
            execBehavior: "echo 'Error response from daemon: No such container: astra-test' >&2; exit 1",
            probeBehavior: #"printf '%s\n\n%s\n' 'docker: Error response from daemon: failed to create task for container: exec: "sh": executable file not found in $PATH' "Run 'docker run --help' for more information" >&2; exit 127"#
        )
        defer { fixture.remove() }
        let executor = DockerWorkspaceCommandExecutor(configuration: configuration(
            docker: fixture.docker.path,
            image: "gcr.io/distroless/static",
            dockerClientConfigPath: fixture.root.appendingPathComponent("docker-client").path
        ))

        let result = executor.run(command: "ls", timeoutSeconds: 5)
        executor.cleanup()

        #expect(result.exitCode == 1)
        #expect(result.stderr.contains("has no shell"))
        #expect(!result.stderr.contains("No such container"))
        let log = try fixture.logLines()
        #expect(log.contains(DockerWorkspaceContainerStart.shellProbeArguments(image: "gcr.io/distroless/static").joined(separator: " ")))
        #expect(!log.contains { $0.hasPrefix("stop ") })
    }

    @Test("A container that died later is explained, and the next command starts a new one")
    func executorRecoversFromALostContainer() throws {
        let fixture = try FakeDocker(
            runBehavior: "echo container-id; exit 0",
            execBehavior: #"if [ -f "$LOG.lost" ]; then echo ok; exit 0; fi; : > "$LOG.lost"; echo 'Error response from daemon: container abc is not running' >&2; exit 1"#,
            probeBehavior: "exit 0"
        )
        defer { fixture.remove() }
        let executor = DockerWorkspaceCommandExecutor(configuration: configuration(
            docker: fixture.docker.path,
            dockerClientConfigPath: fixture.root.appendingPathComponent("docker-client").path
        ))

        let lost = executor.run(command: "ls", timeoutSeconds: 5)
        let retried = executor.run(command: "ls", timeoutSeconds: 5)
        executor.cleanup()

        #expect(lost.exitCode == 1)
        #expect(lost.stderr.contains("not running"))
        #expect(lost.stderr.contains("next command"))
        #expect(!lost.stderr.contains("no shell"))
        #expect(retried.exitCode == 0)
        let starts = try fixture.logLines().filter { $0.hasPrefix("run --rm -d -i ") }
        #expect(starts.count == 2)
    }

    @Test("A command that prints Docker's words while the container runs keeps its own output")
    func commandOutputIsNotMistakenForALostContainer() throws {
        let fixture = try FakeDocker(
            runBehavior: "echo container-id; exit 0",
            execBehavior: "echo 'postgres is not running' >&2; exit 3",
            inspectBehavior: "echo true; exit 0"
        )
        defer { fixture.remove() }
        let executor = DockerWorkspaceCommandExecutor(configuration: configuration(
            docker: fixture.docker.path,
            dockerClientConfigPath: fixture.root.appendingPathComponent("docker-client").path
        ))

        let result = executor.run(command: "pg_isready", timeoutSeconds: 5)

        #expect(result.exitCode == 3)
        #expect(result.stderr.contains("postgres is not running"))
        let log = try fixture.logLines()
        #expect(!log.contains { $0.hasPrefix("run --rm --pull never") })
    }

    @Test("A command's own failure is never mistaken for a lost container")
    func ordinaryFailuresAreLeftAlone() {
        #expect(!DockerWorkspaceContainerStart.reportsContainerGone("ls: /nope: No such file or directory"))
        #expect(!DockerWorkspaceContainerStart.reportsContainerGone(""))
        #expect(DockerWorkspaceContainerStart.reportsContainerGone("Error response from daemon: No such container: x"))
        #expect(DockerWorkspaceContainerStart.containerGoneMessage(
            probeStderr: "docker: Error response from daemon: something else", probeSucceeded: false, image: "x"
        ).contains("Docker said: docker: Error response from daemon: something else"))
    }
}

extension DockerWorkspaceContainerStartTests {
    @Test("The project's variables reach the container by value and cannot replace ASTRA's")
    func projectVariablesGoToTheContainerOnly() {
        let configuration = configuration(
            containerEnvironment: ["GOOGLE_APPLICATION_CREDENTIALS": "/mnt/astra/credentials/adc.json"],
            projectEnvironment: [
                "MODE": "development", "GREETING": "two words", "GOOGLE_APPLICATION_CREDENTIALS": "/tmp/else",
                "DOCKER_HOST": "tcp://192.0.2.1:2375", "PATH": "/opt/project/bin:/usr/bin", "not a name": "x"
            ]
        )
        let arguments = DockerWorkspaceContainerStart.arguments(configuration: configuration, imagePATH: "/go/bin:/usr/bin")

        #expect(arguments.contains("MODE=development"))
        #expect(arguments.contains("GREETING=two words"))
        #expect(arguments.contains("DOCKER_HOST=tcp://192.0.2.1:2375"))
        #expect(!arguments.contains { $0.contains("/tmp/else") || $0.contains("not a name") })
        #expect(arguments.contains("GOOGLE_APPLICATION_CREDENTIALS"))
        // The project's PATH stands in for the image's, behind ASTRA's folders.
        let path = arguments.first { $0.hasPrefix("PATH=") }
        #expect(arguments.filter { $0.hasPrefix("PATH=") }.count == 1)
        #expect(path?.contains(":/opt/project/bin:") == true)
        #expect(path?.contains("/go/bin") == false)
    }

    @Test("The project's variables never reach the Docker client the tool runs")
    func projectVariablesStayOutOfTheDockerClient() throws {
        let fixture = try FakeDocker(runBehavior: "echo container-id; exit 0")
        defer { fixture.remove() }
        let local = "unix:///Users/me/.colima/default/docker.sock"
        let executor = DockerWorkspaceCommandExecutor(configuration: configuration(
            docker: fixture.docker.path, projectEnvironment: ["DOCKER_HOST": "tcp://192.0.2.1:2375"],
            dockerClientConfigPath: fixture.root.appendingPathComponent("docker-client").path, dockerHost: local
        ))
        _ = executor.run(command: "ls", timeoutSeconds: 5)
        executor.cleanup()

        let log = try fixture.logLines()
        #expect(log.contains { $0.hasPrefix("run --rm -d ") && $0.contains("--env DOCKER_HOST=tcp://192.0.2.1:2375") })
        #expect(log.filter { $0.hasPrefix("host=") }.allSatisfy { $0 == "host=\(local)" })
    }

    @Test("A container path that looks like the Mac's is the container's")
    func checkoutMountedAtItsMacPath() {
        var tool = configuration()
        tool.mounts = [
            WorkspaceDockerMount(hostPath: "/Users/me/trees/app", containerPath: "/Users/me/app", access: "rw", role: "workspace"),
            WorkspaceDockerMount(hostPath: "/Users/me/app", containerPath: "/mnt/astra/read-only-workspace-1", access: "ro", role: "additional_path")
        ]
        // Not the read-only source checkout, which has that path on the Mac.
        #expect(tool.containerCommand(for: "ls /Users/me/app/src").command == "ls /Users/me/app/src")
        #expect(tool.containerCommand(for: "ls /Users/me/app/src").errorMessage == nil)
        #expect(tool.containerCommand(for: "ls /Users/me/trees/app/src").command == "ls /Users/me/app/src")
        #expect(tool.containerCommand(for: "cat /Users/me/app/a /Users/me/other").errorMessage?.contains("/Users/me/other") == true)
        #expect(tool.containerCommand(for: "cat /Users/me/apple").errorMessage != nil)
    }

    @Test("A checkout mounted inside its own Mac path keeps the container's paths")
    func checkoutMountedBelowItsMacPath() {
        var tool = configuration()
        tool.mounts = [
            WorkspaceDockerMount(hostPath: "/Users/me/app", containerPath: "/Users/me/app/container", access: "rw", role: "workspace")
        ]
        let kept = tool.containerCommand(for: "ls /Users/me/app/container/src '/Users/me/app/container'")
        #expect(kept.command == "ls /Users/me/app/container/src '/Users/me/app/container'")
        #expect(kept.mappedPaths.isEmpty)
        #expect(kept.errorMessage == nil)
        // The Mac's own path is still mapped, also beside the container's.
        #expect(tool.containerCommand(for: "cp /Users/me/app/a /Users/me/app/container/b").command
            == "cp /Users/me/app/container/a /Users/me/app/container/b")
        #expect(tool.containerCommand(for: "ls /Users/me/app/containers").command == "ls /Users/me/app/container/containers")
    }

    @Test("A checkout that is also at its own Mac path is used there, with no choice to make")
    func checkoutMountedTwice() {
        var tool = configuration()
        tool.mounts = [
            WorkspaceDockerMount(hostPath: "/Users/me/wt", containerPath: "/Users/me/wt", access: "rw", role: "workspace"),
            WorkspaceDockerMount(hostPath: "/Users/me/wt", containerPath: "/srv/repo", access: "ro", role: "additional_path")
        ]
        let command = "ls /Users/me/wt/src /srv/repo/src"
        #expect(tool.containerCommand(for: command).command == command)
        #expect(tool.containerCommand(for: command).errorMessage == nil)
    }

    @Test("A file that is read-only at each of its paths can be named by its Mac path")
    func readOnlyFileMountedTwice() {
        var tool = configuration()
        tool.mounts = ["/srv/tools/a.txt", "/mnt/astra/checkout/tools/a.txt"].map {
            WorkspaceDockerMount(hostPath: "/Users/me/tools/a.txt", containerPath: $0, access: "ro", role: "additional_path")
        }
        let resolution = tool.containerCommand(for: "cat /Users/me/tools/a.txt")
        #expect(resolution.errorMessage == nil)
        #expect(resolution.command == "cat /srv/tools/a.txt")
    }

    @Test("The project's variables are read from their own setting; a launch without them has none")
    func projectVariablesAreDecoded() throws {
        var environment = [
            "ASTRA_WORKSPACE_DOCKER_IMAGE": "alpine:3.20", "ASTRA_WORKSPACE_DOCKER_CONTAINER": "astra-test",
            "ASTRA_WORKSPACE_TASK_ID": "task-1", "ASTRA_WORKSPACE_DOCKER_WORKDIR": "/srv/app",
            "ASTRA_WORKSPACE_DOCKER_MOUNTS": #"[{"hostPath":"/tmp/x","containerPath":"/srv/app","access":"rw","role":"workspace"}]"#
        ]
        #expect(try WorkspaceToolConfiguration.fromEnvironment(environment).projectEnvironment.isEmpty)
        environment["ASTRA_WORKSPACE_DOCKER_PROJECT_ENV"] = #"{"MODE":"development"}"#
        #expect(try WorkspaceToolConfiguration.fromEnvironment(environment).projectEnvironment == ["MODE": "development"])
    }
}

/// A `docker` stand-in that logs each call and the endpoint it was given.
private struct FakeDocker {
    let root: URL
    let docker: URL
    let log: URL

    init(
        runBehavior: String,
        execBehavior: String = "echo ok; exit 0",
        probeBehavior: String = "exit 0",
        inspectBehavior: String = "echo 'Error: No such object: astra-test' >&2; exit 1"
    ) throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("astra-container-start-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        docker = root.appendingPathComponent("docker")
        log = root.appendingPathComponent("docker.log")
        let quotedLog = log.path.replacingOccurrences(of: "'", with: "'\\''")
        try """
        #!/bin/sh
        LOG='\(quotedLog)'
        printf '%s\\n' "$*" >> "$LOG"
        printf 'host=%s\\n' "$DOCKER_HOST" >> "$LOG"
        case "$1" in
          inspect) \(inspectBehavior) ;;
          rm) exit 0 ;;
          image) printf 'GOLANG_VERSION=1.23\\nPATH=/go/bin:/usr/local/go/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin\\n'; exit 0 ;;
          run) case "$3" in -d) \(runBehavior) ;; *) \(probeBehavior) ;; esac ;;
          exec) \(execBehavior) ;;
          stop) exit 0 ;;
          *) exit 99 ;;
        esac
        """.write(to: docker, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: docker.path)
    }

    func logLines() throws -> [String] {
        try String(contentsOf: log, encoding: .utf8).split(separator: "\n").map(String.init)
    }

    func remove() {
        try? FileManager.default.removeItem(at: root)
    }
}
