import Foundation
import Testing
import ASTRAModels
import ASTRAPersistence
@testable import ASTRA
import ASTRACore
import WorkspaceToolSupport

/// `gcloud` and `bq` in a task's container. With the person's Google
/// credential connected to the container they are project commands; without
/// it the container shell refuses them by name, as it always refuses the
/// tools whose sign-in stays on the Mac.
@Suite("Container Google Cloud Commands")
struct ContainerGoogleCloudCommandTests {
    private static let gcloudFolder = "/root/.config/gcloud"

    private func configuration(
        credentialMount: WorkspaceDockerMount? = WorkspaceDockerMount(
            hostPath: "/tmp/home/.config/gcloud", containerPath: gcloudFolder, access: "ro", role: "credential"
        ),
        containerEnvironment: [String: String] = [
            "CLOUDSDK_CONFIG": gcloudFolder,
            "GOOGLE_APPLICATION_CREDENTIALS": gcloudFolder + "/application_default_credentials.json"
        ],
        dockerExecutable: String = "docker",
        workspaceHostPath: String = "/tmp/workspace"
    ) -> WorkspaceToolConfiguration {
        WorkspaceToolConfiguration(
            dockerExecutable: dockerExecutable,
            image: "astra/workspace:latest",
            containerName: "astra-test",
            workdir: "/workspace",
            network: "bridge",
            taskID: "task-1",
            runID: "run-1",
            mounts: [
                WorkspaceDockerMount(hostPath: workspaceHostPath, containerPath: "/workspace", access: "rw", role: "workspace")
            ] + (credentialMount.map { [$0] } ?? []),
            containerEnvironment: containerEnvironment,
            dockerClientConfigPath: workspaceHostPath + "/docker-client"
        )
    }

    @Test("With the Google credential connected, gcloud and bq run in the container")
    func connectedCredentialAllowsGoogleCloudCommands() {
        let connected = configuration()
        #expect(connected.connectsGoogleCredential)

        let commands = [
            "gcloud auth application-default print-access-token --quiet >/dev/null 2>&1; echo $?",
            "bq query --use_legacy_sql=false 'select count(*) from dataset.table'",
            "gcloud storage ls gs://bucket/folder",
            "cd /tmp/workspace && bq ls --format=json",
            "echo \"project: $(gcloud config get-value project 2>/dev/null)\"",
            "sh -c 'gcloud auth list'",
            "python3 -c \"import subprocess; subprocess.run(['bq', 'ls'])\"",
            "/usr/bin/gcloud --version && /usr/local/bin/bq version"
        ]
        for command in commands {
            let resolution = connected.containerCommand(for: command)
            #expect(resolution.errorMessage == nil, "Expected the container to run: \(command)")
        }
        #expect(connected.containerCommand(for: "cd /tmp/workspace && bq ls --format=json").command
            == "cd /workspace && bq ls --format=json")
    }

    @Test("With the Google credential connected, GitHub, Jira and SSH tools are still refused")
    func connectedCredentialStillRefusesOtherHostTools() {
        let connected = configuration()
        let refused = [
            ("gh pr view 12 --comments", "gh"),
            ("jira issue list", "jira"),
            ("ssh build-host hostname", "ssh"),
            ("gcloud auth list && gh pr view 12", "gh"),
            ("bq ls | ssh build-host cat", "ssh"),
            ("python3 -c \"import os; os.system('ssh build-host hostname')\"", "ssh"),
            ("echo $(gh api repos/owner/repo)", "gh"),
            ("sh -c 'gcloud auth list; ssh build-host hostname'", "ssh"),
            ("printf '12\\n' | xargs gh pr view", "gh")
        ]
        for (command, tool) in refused {
            let resolution = connected.containerCommand(for: command)
            #expect(
                resolution.errorMessage?.contains("host control-plane CLI '\(tool)'") == true,
                "Expected '\(tool)' to be refused in: \(command)"
            )
        }

        // A command word ASTRA cannot read could still be one of those three.
        let opaque = connected.containerCommand(for: "export cmd=gcloud; $cmd auth list")
        #expect(opaque.errorMessage?.contains("shell expansions ASTRA cannot safely evaluate") == true)
    }

    @Test("Without a connected Google credential, gcloud and bq are refused with the message")
    func missingCredentialRefusesGoogleCloudCommands() {
        let workspaceOnly = configuration(credentialMount: nil, containerEnvironment: [:])
        #expect(!workspaceOnly.connectsGoogleCredential)

        let gcloud = workspaceOnly.containerCommand(
            for: "gcloud auth application-default print-access-token --quiet >/dev/null 2>&1; echo $?"
        )
        #expect(gcloud.errorMessage?.contains("host control-plane CLI 'gcloud'") == true)
        #expect(gcloud.errorMessage?.contains("Google Cloud capability") == true)

        let bq = workspaceOnly.containerCommand(for: "bq query --use_legacy_sql=false 'select 1'")
        #expect(bq.errorMessage?.contains("host control-plane CLI 'bq'") == true)
        #expect(bq.errorMessage?.contains("BigQuery capability") == true)

        for (command, tool) in [("gh pr view 12", "gh"), ("jira issue list", "jira"), ("ssh build-host hostname", "ssh")] {
            #expect(workspaceOnly.containerCommand(for: command).errorMessage?.contains("host control-plane CLI '\(tool)'") == true)
        }
    }

    @Test("Only ASTRA's own credential mount at the gcloud folder counts as connected")
    func onlyTheCredentialMountCounts() {
        let variableOnly = configuration(credentialMount: nil)
        let mountOnly = configuration(containerEnvironment: [:])
        let otherFolder = configuration(credentialMount: WorkspaceDockerMount(
            hostPath: "/tmp/home/keys", containerPath: "/keys", access: "ro", role: "credential"
        ))
        let ordinaryMount = configuration(credentialMount: WorkspaceDockerMount(
            hostPath: "/tmp/home/.config/gcloud", containerPath: Self.gcloudFolder, access: "ro", role: "additional_path"
        ))
        for notConnected in [variableOnly, mountOnly, otherFolder, ordinaryMount] {
            #expect(!notConnected.connectsGoogleCredential)
            #expect(notConnected.containerCommand(for: "bq ls").errorMessage?.contains("host control-plane CLI 'bq'") == true)
            #expect(notConnected.containerCommand(for: "gcloud auth list").errorMessage?.contains("host control-plane CLI 'gcloud'") == true)
        }

        let trailingSlash = configuration(containerEnvironment: ["CLOUDSDK_CONFIG": Self.gcloudFolder + "/"])
        #expect(trailingSlash.connectsGoogleCredential)
    }

    @Test("The container shell sends a bq command to Docker only when the credential is connected")
    func executorRunsGoogleCloudCommandOnlyWhenConnected() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("astra-workspace-google-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let docker = root.appendingPathComponent("docker")
        let log = root.appendingPathComponent("docker.log")
        let quotedLogPath = log.path.replacingOccurrences(of: "'", with: "'\\''")
        try """
        #!/bin/sh
        printf '%s\\n' "$*" >> '\(quotedLogPath)'
        case "$1" in
          exec) echo dataset_one; exit 0 ;;
          *) exit 1 ;;
        esac
        """.write(to: docker, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: docker.path)

        let refused = DockerWorkspaceCommandExecutor(
            configuration: configuration(
                credentialMount: nil, containerEnvironment: [:], dockerExecutable: docker.path, workspaceHostPath: root.path
            )
        ).run(command: "bq ls", timeoutSeconds: 5)
        #expect(refused.exitCode == 2)
        #expect(refused.stderr.contains("host control-plane CLI 'bq'"))
        #expect(!FileManager.default.fileExists(atPath: log.path))

        let ran = DockerWorkspaceCommandExecutor(
            configuration: configuration(dockerExecutable: docker.path, workspaceHostPath: root.path)
        ).run(command: "bq ls", timeoutSeconds: 5)
        #expect(ran.exitCode == 0)
        #expect(ran.stdout.contains("dataset_one"))
        let calls = try String(contentsOf: log, encoding: .utf8)
        #expect(calls.contains("exec -i --workdir /workspace astra-test sh -c bq ls"))
    }

    // MARK: - From the task's saved environment

    private func makeTask(connectingCredential: Bool, in root: String) -> (AgentTask, WorkspaceExecutionEnvironment) {
        let workspace = Workspace(name: "Docker", primaryPath: root)
        let task = AgentTask(title: "Run", goal: "Run in container", workspace: workspace)
        let environment = WorkspaceExecutionEnvironment(
            id: "image:test",
            kind: .dockerImage,
            displayName: "Test Image",
            image: "astra/test:latest",
            credentialProjections: connectingCredential
                ? [ExecutionEnvironmentCredentialProjection.gcpADC(
                    hostPath: (root as NSString).appendingPathComponent(".config/gcloud")
                )]
                : []
        )
        task.executionEnvironmentSnapshotJSON = ExecutionEnvironmentStore.encode(environment)
        return (task, environment)
    }

    private func makeTempDir(_ name: String) throws -> String {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url.path
    }

    @MainActor
    @Test("What ASTRA hands the container shell follows the task's connected credential")
    func shellConfigurationFollowsTheTaskEnvironment() throws {
        let root = try makeTempDir("docker-google-route")
        defer { try? FileManager.default.removeItem(atPath: root) }

        for connectingCredential in [true, false] {
            let (task, environment) = makeTask(connectingCredential: connectingCredential, in: root)

            // The helper the provider starts reads these.
            let variables = DockerWorkspaceMCPProjection.environmentVariables(
                task: task, environment: environment, currentDirectory: root, runID: UUID(),
                dockerRuntime: .environmentLookup
            )
            let helper = try WorkspaceToolConfiguration.fromEnvironment(variables)
            #expect(helper.connectsGoogleCredential == connectingCredential)
            #expect((helper.containerCommand(for: "bq query 'select 1'").errorMessage == nil) == connectingCredential)
            #expect((helper.containerCommand(for: "gcloud storage ls").errorMessage == nil) == connectingCredential)
            #expect(helper.containerCommand(for: "gh pr view 1").errorMessage != nil)

            // The container itself is made from this one.
            var planned = environment
            planned.mounts = DockerExecutionPlanner.mountPlan(currentDirectory: root, environment: environment, task: task)
            let specification = try #require(
                WorkspaceContainerSpecification(environment: planned, currentDirectory: root, taskID: task.id)
            )
            #expect(specification.configuration.connectsGoogleCredential == connectingCredential)

            // On a read-only folder the two tools can only sign in with the
            // file the libraries read; the container is told to use it.
            let file = "/root/.config/gcloud/application_default_credentials.json"
            #expect(helper.containerEnvironment["CLOUDSDK_AUTH_CREDENTIAL_FILE_OVERRIDE"] == (connectingCredential ? file : nil))
            #expect(helper.containerEnvironment["GOOGLE_APPLICATION_CREDENTIALS"] == (connectingCredential ? file : nil))
        }
    }

    @MainActor
    @Test("After Not now the task's container shell refuses gcloud and bq, whatever its environment still carries")
    func notNowKeepsRefusing() throws {
        let root = try makeTempDir("docker-google-not-now")
        defer { try? FileManager.default.removeItem(atPath: root) }
        let (task, connected) = makeTask(connectingCredential: true, in: root)
        let (other, _) = makeTask(connectingCredential: true, in: root)
        let credential = ExecutionEnvironmentCredentialProjection.gcpADCID

        // The answer disconnects the credential. One that comes back some
        // other way does not count for the task that said no.
        var declined = connected
        declined.decline(credential, onlyIn: task.id)
        var carrying = declined
        carrying.setCredentialProjections(connected.effectiveCredentialProjections)
        #expect(carrying.declines(credential, for: task.id) && !carrying.effectiveCredentialProjections.isEmpty)

        for environment in [declined, carrying] {
            task.executionEnvironmentSnapshotJSON = ExecutionEnvironmentStore.encodeSnapshot(environment)
            #expect(DockerExecutionPlanner.credentialProjectionEnvironment(environment: environment, taskID: task.id).isEmpty)
            for shell in try shells(task: task, environment: environment, root: root) {
                #expect(!shell.connectsGoogleCredential)
                // `PATH` for the project's own tools stays; nothing leads to the credential.
                #expect(shell.containerEnvironment.allSatisfy { name, value in
                    !name.hasPrefix("CLOUDSDK_") && !name.hasPrefix("GOOGLE_") && !value.contains("gcloud")
                })
                #expect(shell.containerCommand(for: "bq ls").errorMessage?.contains("host control-plane CLI 'bq'") == true)
                #expect(shell.containerCommand(for: "gcloud storage ls").errorMessage?.contains("host control-plane CLI 'gcloud'") == true)
            }
            let prompt = try #require(AgentPromptExecutionEnvironmentSection.section(for: task, codeDir: root)).text
            #expect(prompt.contains("so ASTRA refuses `gcloud` and `bq` in it."))
            // The person just said no; the agent does not ask for it again.
            #expect(!prompt.contains("connecting Google Cloud to the project's container"))
        }

        // The no was said in one task and is not another task's.
        other.executionEnvironmentSnapshotJSON = ExecutionEnvironmentStore.encodeSnapshot(carrying)
        for shell in try shells(task: other, environment: carrying, root: root) {
            #expect(shell.connectsGoogleCredential)
            #expect(shell.containerCommand(for: "bq ls").errorMessage == nil)
        }
    }

    /// The two a launch makes: what the helper reads, and what the container is made from.
    @MainActor
    private func shells(
        task: AgentTask, environment: WorkspaceExecutionEnvironment, root: String
    ) throws -> [WorkspaceToolConfiguration] {
        var planned = environment
        planned.mounts = DockerExecutionPlanner.mountPlan(currentDirectory: root, environment: environment, task: task)
        let specification = try #require(
            WorkspaceContainerSpecification(environment: planned, currentDirectory: root, taskID: task.id)
        )
        return [
            try WorkspaceToolConfiguration.fromEnvironment(DockerWorkspaceMCPProjection.environmentVariables(
                task: task, environment: environment, currentDirectory: root, runID: UUID(), dockerRuntime: .environmentLookup
            )),
            specification.configuration
        ]
    }

    @MainActor
    @Test("A provider that reaches the container through its own shell is told the same")
    func relayPromptSaysWhereGoogleCloudCommandsRun() throws {
        let root = try makeTempDir("docker-google-relay")
        defer { try? FileManager.default.removeItem(atPath: root) }

        for connectingCredential in [true, false] {
            let (task, _) = makeTask(connectingCredential: connectingCredential, in: root)
            let text = try #require(AgentPromptExecutionEnvironmentSection.section(
                for: task, codeDir: root, runtimeProfile: .defaultProfile(for: .openCodeCLI)
            )).text
            #expect(text.contains("astra-workspace exec -- "))
            #expect(text.contains("so `gcloud` and `bq` run in the container") == connectingCredential)
            #expect(text.contains("so ASTRA refuses `gcloud` and `bq` in it.") == !connectingCredential)
            #expect(text.contains("run them there, inside `astra-workspace`, and not through `astra-host-control`"))
        }
    }

    @MainActor
    @Test("The agent is told where gcloud and bq run, with and without the credential")
    func promptSaysWhereGoogleCloudCommandsRun() throws {
        let root = try makeTempDir("docker-google-prompt")
        defer { try? FileManager.default.removeItem(atPath: root) }

        let (connectedTask, _) = makeTask(connectingCredential: true, in: root)
        let connected = try #require(AgentPromptExecutionEnvironmentSection.section(for: connectedTask, codeDir: root)).text
        #expect(connected.contains("Google Cloud commands: the Google credential is connected to this container, so `gcloud` and `bq` run in the container"))
        #expect(connected.contains("change or delete something only when the user asked for that change"))
        #expect(connected.contains("the gcloud folder is read-only: name the project with `--project` or `--project_id`"))
        #expect(!connected.contains("ASTRA refuses `gcloud` and `bq`"))
        #expect(!connected.contains("report BigQuery data access as unavailable"))

        let (plainTask, _) = makeTask(connectingCredential: false, in: root)
        let plain = try #require(AgentPromptExecutionEnvironmentSection.section(for: plainTask, codeDir: root)).text
        #expect(plain.contains("Credential projections: none."))
        #expect(plain.contains("Google Cloud commands: no Google credential is connected to this container, so ASTRA refuses `gcloud` and `bq` in it."))
        #expect(plain.contains("connecting Google Cloud to the project's container would let `bq` run there"))
        #expect(plain.contains("BigQuery data access has no route in this task unless an approved BigQuery capability is listed"))
        #expect(!plain.contains("the Google credential is connected to this container"))

        // Both name the line the routing contract defers to.
        for text in [connected, plain] {
            #expect(text.contains("The `Google Cloud commands:` line above says whether `gcloud` and `bq` run in this task's container"))
            #expect(text.contains("BigQuery data access is not available through host-control"))
        }

        for task in [connectedTask, plainTask] {
            let relay = try #require(AgentPromptExecutionEnvironmentSection.section(
                for: task, codeDir: root, runtimeProfile: .defaultProfile(for: .openCodeCLI)
            )).text
            #expect(relay.contains("The `Google Cloud commands:` line above says whether `gcloud` and `bq` run in this task's container"))
            #expect(!relay.contains("report BigQuery data access as unavailable"))
        }
        #expect(DockerWorkspaceRelayPromptGuidance.connectorAPIGuidance.contains(
            "The `Google Cloud commands:` line of the Execution Environment section says whether `gcloud` and `bq` run in this task's container"
        ))
        #expect(!DockerWorkspaceRelayPromptGuidance.connectorAPIGuidance.contains("report BigQuery data access as unavailable"))
    }

    @MainActor
    @Test("A provider that runs inside the container gets no line about the container shell")
    func providerInContainerHasNoGoogleCloudLine() throws {
        let root = try makeTempDir("docker-google-provider")
        defer { try? FileManager.default.removeItem(atPath: root) }
        let workspace = Workspace(name: "Docker", primaryPath: root)
        let task = AgentTask(title: "Run", goal: "Run in container", workspace: workspace)
        task.executionEnvironmentSnapshotJSON = ExecutionEnvironmentStore.encode(WorkspaceExecutionEnvironment(
            id: "image:test",
            kind: .dockerImage,
            displayName: "Test Image",
            image: "astra/test:latest",
            providerPlacement: .container
        ))

        let section = try #require(AgentPromptExecutionEnvironmentSection.section(for: task, codeDir: root))
        #expect(section.text.contains("Provider placement: container"))
        #expect(!section.text.contains("Google Cloud commands:"))
    }
}
