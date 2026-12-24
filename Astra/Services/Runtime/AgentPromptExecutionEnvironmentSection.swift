import Foundation
import ASTRACore
import ASTRAModels
import ASTRAPersistence

@MainActor
enum AgentPromptExecutionEnvironmentSection {
    static func section(
        for task: AgentTask, codeDir: String, runtimeProfile: AgentRuntimeCapabilityProfile? = nil
    ) -> PromptContextSection? {
        let environment = DockerExecutionPlanner.resolveEnvironment(for: task)
        guard environment.isContainerized else { return nil }

        let mapper = ExecutionEnvironmentPathMapper(mounts: environment.mounts)
        // The task's snapshot holds no mounts. For a project's definition the
        // checkout's path is not always the environment's own, so it comes
        // from the plan the launch will make.
        let codeDirMapper = environment.isProjectDefinition
            ? ExecutionEnvironmentPathMapper(mounts: DockerExecutionPlanner.mountPlan(
                currentDirectory: codeDir, environment: environment, task: task
            ))
            : mapper
        let copiesOfCheckout = codeDirMapper.mounts.filter {
            $0.role == .additionalPath && $0.hostPath == WorkspacePathPresentation.standardizedPath(codeDir)
        }
        let containerCodeDir = codeDirMapper.containerPath(forHostPath: codeDir) ?? environment.containerWorkingDirectory
        let taskDir = TaskWorkspaceAccess(task: task).taskFolder
        let containerTaskDir = mapper.containerPath(forHostPath: taskDir) ?? "/astra/task"
        let credentialLine = credentialProjectionLine(for: environment, taskID: task.id)
            + googleCloudCommandsLine(for: environment, task: task, codeDir: codeDir)
        if environment.workspaceCommandsRunInsideContainer {
            let profile = runtimeProfile ?? AgentRuntimeCapabilityProfileService.detectedProfile(for: task.resolvedRuntimeID)
            let usesRelay = profile.dockerWorkspaceShellRoute == .commandLine
            return PromptContextSection(
                kind: .supportingContext,
                text: """
                Execution Environment: \(environment.displayName) (\(environment.kind.rawValue))
                Provider placement: host macOS
                Workspace command executor: Docker image \(environment.image ?? environment.displayName)
                Container working directory: \(containerCodeDir)
                Container task output folder: \(containerTaskDir)
                \(credentialLine)\(definitionLines(for: environment, task: task, codeDir: codeDir, copies: copiesOfCheckout))
                \(commandRouteLines(usesRelay: usesRelay, containerCodeDir: containerCodeDir))
                When checking cloud-backed tools, verify credential readiness from inside the container before declaring GCP ready: inspect `CLOUDSDK_CONFIG`, `GOOGLE_APPLICATION_CREDENTIALS`, and whether the credentials file exists, then run a non-destructive auth check such as `gcloud auth application-default print-access-token --quiet >/dev/null` only if gcloud is installed. Never print access tokens into tool output or logs. If this section says `Credential projections: none.`, report GCP credentials as not projected instead of inferring readiness from dbt parse or project files.\(hostVirtualEnvironmentLine(checkout: containerCodeDir, volumes: volumePaths(for: environment, task: task, codeDir: codeDir)))
                """,
                sourcePointers: [codeDir, taskDir].map {
                    PromptContextSourcePointer(label: "workspace path", target: $0)
                }
            )
        }
        return PromptContextSection(
            kind: .supportingContext,
            text: """
            Execution Environment: \(environment.displayName) (\(environment.kind.rawValue))
            Provider placement: container
            Container working directory: \(containerCodeDir)
            Container task output folder: \(containerTaskDir)
            \(credentialLine)
            Host workspace files are bind-mounted into the container; use the container paths above while running commands.
            """,
            sourcePointers: [codeDir, taskDir].map {
                PromptContextSourcePointer(label: "workspace path", target: $0)
            }
        )
    }

    /// How this run's agent reaches the container. A run has one way in, and
    /// this names no other.
    private static func commandRouteLines(usesRelay: Bool, containerCodeDir: String) -> String {
        if usesRelay {
            return """
            \(DockerWorkspaceRelayPromptGuidance.route)
            \(DockerWorkspaceRelayPromptGuidance.hostContract)
            \(DockerWorkspaceRelayPromptGuidance.pathMapping) The host workspace path is mounted at \(containerCodeDir). Do not run `cd /Users/...` or use other host filesystem paths inside Docker commands; use \(containerCodeDir) and the container task folder above.
            Prefer tools installed in the image environment. Check a tool by name in the container, such as `astra-workspace exec -- 'command -v dbt && dbt --version'`, before you say it is missing.
            """
        }
        return """
        Run project commands with the ASTRA workspace MCP tool; it executes inside the Docker container. Use `workspace_shell` only for short checks; synchronous shell calls are intentionally bounded and will reject long-running build/test/dbt commands. For long-running commands such as `dbt build`, `docker build`, test suites, migrations, or cloud operations, use `workspace_job_start`, then inspect progress with `workspace_job_status`, `workspace_job_tail`, and short `workspace_job_wait` polling windows. Claude-style and Codex runtimes call these as `mcp__astra_workspace__<tool>`; the short shell tool is `mcp__astra_workspace__workspace_shell`, and durable jobs start with `mcp__astra_workspace__workspace_job_start`. GitHub Copilot CLI displays the same tools as `astra_workspace-<tool>`, including `astra_workspace-workspace_shell` and `astra_workspace-workspace_job_start`. Do not use native host Bash for project commands in this workspace. Host workspace files are bind-mounted into the container; use the container paths above while running commands and report host paths in final summaries when relevant.
        \(HostControlPlanePromptGuidance.dockerRoutingContract)
        Path mapping: inside workspace MCP tools, the host workspace path is mounted at \(containerCodeDir). Do not run `cd /Users/...` or use other host filesystem paths inside Docker commands; use \(containerCodeDir) and the container task folder above.
        Prefer tools installed in the image environment. Check tools by name from the container PATH, such as `command -v dbt && dbt --version`, through the ASTRA workspace MCP tool. Start long validations as managed jobs so ASTRA can track heartbeats, logs, and result files while the provider is quiet.
        """
    }

    /// What the agent needs to know about a container the project defines for
    /// itself: where the folder it describes is, and what is missing from it.
    /// Empty for an image a person named.
    private static func definitionLines(
        for environment: WorkspaceExecutionEnvironment,
        task: AgentTask,
        codeDir: String,
        copies: [ExecutionEnvironmentMount]
    ) -> String {
        guard environment.isProjectDefinition else { return "" }
        var lines: [String] = []
        let taskAccess = TaskWorkspaceAccess(task: task)
        if let folder = ContainerDefinitionMountLayout.resolve(
            environment: environment, currentDirectory: codeDir, taskAccess: taskAccess
        )?.definitionFolder {
            lines.append("The folder this container was defined for (\(folder)) is mounted at \(environment.containerWorkingDirectory).")
        } else if taskAccess.gitMetadataOccupies(containerPath: environment.containerWorkingDirectory) {
            lines.append("The project's own settings expect the checkout at \(environment.containerWorkingDirectory), which Git needs here. Where they name that path, use the working directory above.")
        }
        for copy in copies {
            lines.append("The checkout can also be read at \(copy.containerPath), the path the project's own settings use. Write to it at the working directory above.")
        }
        let volumes = volumePaths(for: environment, task: task, codeDir: codeDir)
        if !volumes.isEmpty {
            lines.append("These folders are Docker volumes that hold the container's own Linux files, not the Mac's: \(volumes.joined(separator: ", ")). They stay between messages and are shared by the tasks of this checkout. Installing packages there does not change the project's files on the Mac.")
        }
        let services = WorkspaceContainerSpecification.companions(of: environment)
        if !services.isEmpty {
            lines.append("The project's Compose file runs these services beside this container, each in a container of its own on the task's network: "
                + services.map { "\($0.name) (\($0.image))" }.joined(separator: ", ")
                + ". Reach each by its name as the host name, not as localhost. They start and stop with this container, and their data lasts as long as the task's containers do.")
        }
        let leftOut = (environment.leftOutItems ?? []).prefix(12).map(\.item)
        if !leftOut.isEmpty {
            lines.append("Asked for by the project's container definition and not applied by ASTRA: \(leftOut.joined(separator: "; ")).")
        }
        return lines.map { "\n" + $0.replacingOccurrences(of: "\n", with: " ") }.joined()
    }

    private static func volumePaths(
        for environment: WorkspaceExecutionEnvironment, task: AgentTask, codeDir: String
    ) -> [String] {
        guard environment.namedVolumes != nil else { return [] }
        var planned = environment
        planned.mounts = DockerExecutionPlanner.mountPlan(currentDirectory: codeDir, environment: environment, task: task)
        return WorkspaceContainerSpecification(environment: planned, currentDirectory: codeDir, taskID: task.id)?
            .volumes.map(\.containerPath) ?? []
    }

    /// Not for a folder the container keeps in a volume of its own.
    private static func hostVirtualEnvironmentLine(checkout: String, volumes: [String]) -> String {
        let path = (checkout as NSString).appendingPathComponent(".venv")
        guard !volumes.contains(path) else { return "" }
        return "\nDo not use host-created virtual environments from bind-mounted workspace paths, such as `\(path)`; macOS virtualenv symlinks and compiled extensions are not portable to Linux containers."
    }

    /// Asks the configuration the task's container is made from, so this line
    /// and the container shell follow one rule. It is written before the run's
    /// inputs are known; the shell decides with them. Empty when the provider
    /// runs in the container itself: its commands do not pass through that shell.
    private static func googleCloudCommandsLine(
        for environment: WorkspaceExecutionEnvironment, task: AgentTask, codeDir: String
    ) -> String {
        guard environment.workspaceCommandsRunInsideContainer else { return "" }
        var planned = environment
        planned.mounts = DockerExecutionPlanner.mountPlan(currentDirectory: codeDir, environment: environment, task: task)
        let connected = WorkspaceContainerSpecification(environment: planned, currentDirectory: codeDir, taskID: task.id)?
            .configuration.connectsGoogleCredential ?? false
        return "\n" + HostControlPlanePromptGuidance.dockerGoogleCloudCommands(
            credentialInContainer: connected,
            declined: environment.declines(ExecutionEnvironmentCredentialProjection.gcpADCID, for: task.id)
        )
    }

    private static func credentialProjectionLine(for environment: WorkspaceExecutionEnvironment, taskID: UUID) -> String {
        let projections = environment.effectiveCredentialProjections
        guard !projections.isEmpty else {
            guard environment.declines(ExecutionEnvironmentCredentialProjection.gcpADCID, for: taskID) else {
                return "Credential projections: none."
            }
            return "Credential projections: none. The person chose not to connect their Google credential to this container for this task. "
                + "Do not expect Google Cloud access from inside the container, and do not ask for the credential file. "
                + "Say what could not be checked."
        }
        let summary = projections
            .map { "\($0.displayName) mounted \($0.access == .readOnly ? "read-only" : "read-write") at \($0.containerPath)" }
            .joined(separator: "; ")
        return "Credential projections: \(summary)."
    }
}
