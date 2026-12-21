import Foundation
import Testing
@testable import WorkspaceToolSupport

/// The workspace container is made the same way for any image: one whose entry
/// point is an application, one that keeps its tools outside the standard
/// directories, and one that has no shell at all. The app makes it; the
/// workspace tool only runs commands in it.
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
        let arguments = DockerWorkspaceContainerStart.createArguments(configuration: configuration(), imagePATH: nil)

        // `-i` keeps the input open that an image without `sleep` waits on.
        #expect(Array(arguments.prefix(4)) == ["create", "-i", "--name", "astra-test"])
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
        let arguments = DockerWorkspaceContainerStart.createArguments(configuration: configuration(), imagePATH: goPATH)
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
        let arguments = DockerWorkspaceContainerStart.createArguments(configuration: explicit, imagePATH: "/opt/conda/bin")
        #expect(arguments.contains("PATH=/custom/bin"))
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

    @Test("Volumes, labels and the user go where Docker reads them, and a volume's own tools come first on PATH")
    func volumesLabelsAndUser() {
        let arguments = DockerWorkspaceContainerStart.createArguments(
            configuration: configuration(), imagePATH: "/usr/bin", user: "dev",
            volumes: [
                .init(name: "astra-1-packages", containerPath: "/workspace/.venv"),
                .init(name: "astra-1-modules", containerPath: "/workspace/web/node_modules"),
                .init(name: "astra-1-cache", containerPath: "/var/cache/x")
            ],
            labels: ["b": "two", "a": "one"]
        )
        let line = arguments.joined(separator: " ")
        #expect(line.contains("--label a=one --label b=two"))
        #expect(line.contains("--user dev"))
        #expect(line.contains("--volume astra-1-packages:/workspace/.venv --volume astra-1-modules:/workspace/web/node_modules"))
        #expect(arguments.contains { $0.hasPrefix("PATH=/workspace/.venv/bin:/workspace/web/node_modules/.bin:") })
        #expect(!arguments.contains { $0.contains("/var/cache/x/") })
    }

    @Test("The tool runs commands in the container it is given and never makes, stops or removes one")
    func toolOnlyRunsCommands() throws {
        let fixture = try FakeDocker()
        defer { fixture.remove() }
        let executor = DockerWorkspaceCommandExecutor(configuration: configuration(
            docker: fixture.docker.path,
            dockerClientConfigPath: fixture.root.appendingPathComponent("docker-client").path,
            dockerHost: "unix:///Users/me/.colima/default/docker.sock"
        ))

        #expect(executor.run(command: "go version", timeoutSeconds: 5).exitCode == 0)
        #expect(executor.run(command: "go env", timeoutSeconds: 5).exitCode == 0)

        let log = try fixture.logLines()
        #expect(log.filter { !$0.hasPrefix("host=") } == [
            "exec -i --workdir /workspace astra-test sh -c go version", "exec -i --workdir /workspace astra-test sh -c go env"
        ])
        #expect(log.filter { $0.hasPrefix("host=") }.allSatisfy { $0 == "host=unix:///Users/me/.colima/default/docker.sock" })
    }

    @Test("A container that is gone is explained, and the tool does not start one in its place", arguments: [
        ("echo 'Error: No such object: astra-test' >&2; exit 1", "No such container: astra-test"),
        ("echo 'false 2026-12-20T10:00:00Z'; exit 0", "container abc is not running")
    ])
    func toolExplainsALostContainer(inspect: String, docker: String) throws {
        let fixture = try FakeDocker(
            execBehavior: "echo 'Error response from daemon: \(docker)' >&2; exit 1", inspectBehavior: inspect
        )
        defer { fixture.remove() }
        let executor = DockerWorkspaceCommandExecutor(configuration: configuration(
            docker: fixture.docker.path, dockerClientConfigPath: fixture.root.appendingPathComponent("docker-client").path
        ))

        let result = executor.run(command: "ls", timeoutSeconds: 5)

        #expect(result.exitCode == 1)
        #expect(result.stderr == DockerWorkspaceContainerStart.containerGoneMessage)
        #expect(try fixture.logLines().filter { !$0.hasPrefix("host=") }.allSatisfy { $0.hasPrefix("exec ") || $0.hasPrefix("inspect ") })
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
        let fixture = try FakeDocker()
        defer { fixture.remove() }
        let executor = DockerWorkspaceCommandExecutor(configuration: configuration(
            docker: fixture.docker.path,
            dockerClientConfigPath: fixture.root.appendingPathComponent("docker-client").path
        ))
        _ = executor.run(command: "ls", timeoutSeconds: 5)
        let hosts = try fixture.logLines().filter { $0.hasPrefix("host=") }
        #expect(!hosts.isEmpty)
        #expect(hosts.allSatisfy { $0 == "host=" })
    }

    @Test("When Docker does not answer, the command's output stands")
    func anUnansweredCheckIsNotALostContainer() throws {
        let fixture = try FakeDocker(
            execBehavior: "echo 'postgres is not running' >&2; exit 3",
            inspectBehavior: "echo 'Cannot connect to the Docker daemon' >&2; exit 1"
        )
        defer { fixture.remove() }
        let executor = DockerWorkspaceCommandExecutor(configuration: configuration(
            docker: fixture.docker.path,
            dockerClientConfigPath: fixture.root.appendingPathComponent("docker-client").path
        ))

        let result = executor.run(command: "service postgres status", timeoutSeconds: 5)

        #expect(result.stderr.contains("postgres is not running"))
    }

    @Test("A command that prints Docker's words while the container runs keeps its own output")
    func commandOutputIsNotMistakenForALostContainer() throws {
        let fixture = try FakeDocker(
            execBehavior: "echo 'postgres is not running' >&2; exit 3",
            inspectBehavior: "echo true 2026-12-20T10:00:00Z; exit 0"
        )
        defer { fixture.remove() }
        let executor = DockerWorkspaceCommandExecutor(configuration: configuration(
            docker: fixture.docker.path,
            dockerClientConfigPath: fixture.root.appendingPathComponent("docker-client").path
        ))

        let result = executor.run(command: "pg_isready", timeoutSeconds: 5)

        #expect(result.exitCode == 3)
        #expect(result.stderr.contains("postgres is not running"))
    }

    @Test("A command's own failure is never mistaken for a lost container")
    func ordinaryFailuresAreLeftAlone() {
        #expect(!DockerWorkspaceContainerStart.reportsContainerGone("ls: /nope: No such file or directory"))
        #expect(!DockerWorkspaceContainerStart.reportsContainerGone(""))
        #expect(DockerWorkspaceContainerStart.reportsContainerGone("Error response from daemon: No such container: x"))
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
        let arguments = DockerWorkspaceContainerStart.createArguments(configuration: configuration, imagePATH: "/go/bin:/usr/bin")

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
}

/// A `docker` stand-in that logs each call and the endpoint it was given.
private struct FakeDocker {
    let root: URL
    let docker: URL
    let log: URL

    init(
        execBehavior: String = "echo ok; exit 0",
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
          exec) \(execBehavior) ;;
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
