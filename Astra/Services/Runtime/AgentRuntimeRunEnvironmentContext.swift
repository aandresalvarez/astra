import Foundation
import ASTRACore
import ASTRAModels

/// Prepares the two execution-environment views owned by a provider run.
/// Task state retains only durable/static mounts, while the run view also
/// includes current-message inputs whose lifetime is limited to that run.
struct AgentRuntimeRunEnvironmentContext: Sendable, Equatable {
    let taskSnapshot: WorkspaceExecutionEnvironment
    let runSnapshot: WorkspaceExecutionEnvironment
    /// Whether the project's own setup and start commands run beside a
    /// credential in this run's container: what the runner goes by.
    var runsProjectCommands = false

    @MainActor
    static func prepare(
        task: AgentTask,
        currentDirectory: String,
        providerLaunchContextText: String,
        workspaceAccess: TaskExecutionResourceAccess = .exclusive,
        approvedSandboxReadablePaths: [String] = [],
        runsProjectCommands: (WorkspaceExecutionEnvironment) -> Bool = { _ in false }
    ) -> AgentRuntimeRunEnvironmentContext {
        let taskSnapshot = DockerExecutionPlanner.snapshotForRun(
            task: task,
            currentDirectory: currentDirectory,
            workspaceAccess: workspaceAccess
        )
        // Canonicalize, dedupe, and sort exactly how `ReadOnlyResourceContract.paths`
        // orders the read-only *input* grants (task inputs, current-message
        // attachments, and approved sandbox retries) it hands the real launch-time
        // Docker mount call — this is a distinct computation from that contract, but
        // matching its ordering keeps the advertised `/mnt/astra/input-N` mapping in
        // this prompt guidance from drifting out of sync with what actually gets
        // mounted, which would otherwise point the provider at the wrong file.
        let additionalReadOnlyInputPaths = readOnlyInputPaths(
            for: task, contextText: providerLaunchContextText, approvedSandboxReadablePaths: approvedSandboxReadablePaths
        )
        let runSnapshot = DockerExecutionPlanner.snapshotForRun(
            task: task,
            currentDirectory: currentDirectory,
            workspaceAccess: workspaceAccess,
            additionalReadOnlyInputPaths: additionalReadOnlyInputPaths
        )
        return AgentRuntimeRunEnvironmentContext(
            taskSnapshot: taskSnapshot,
            runSnapshot: runSnapshot,
            runsProjectCommands: runsProjectCommands(runSnapshot)
        )
    }

    /// The task's inputs, this message's attachments and the paths the person
    /// let the run read: what the container gets read-only besides its folders.
    @MainActor
    static func readOnlyInputPaths(
        for task: AgentTask, contextText: String, approvedSandboxReadablePaths: [String]
    ) -> [String] {
        let attached = AgentRuntimeAttachmentProjection.readablePaths(for: task, contextText: contextText)
        return Set((attached + approvedSandboxReadablePaths).compactMap { ExecutionSandbox.canonicalize($0) }).sorted()
    }

    /// What only the launch knows about its container, for every prompt it
    /// sends: one built before the launch cannot say it.
    func appendingContainerGuidance(to prompt: String) -> String {
        ([prompt] + [projectCommandGuidance, Self.readOnlyInputGuidance(for: runSnapshot)].compactMap { $0 }).joined(separator: "\n\n")
    }

    /// Whether the project's setup ran. Nil for an image a person named.
    private var projectCommandGuidance: String? {
        guard runSnapshot.isProjectDefinition, runSnapshot.workspaceCommandsRunInsideContainer else { return nil }
        let setup = (runSnapshot.setupCommands ?? []).filter { $0.phase == .create }
        if WorkspaceContainerSpecification.leavesOutProjectCommands(runSnapshot, trusted: runsProjectCommands) {
            let commands = setup.prefix(6).map { "`\(WorkspaceContainerSpecification.line($0))`" }.joined(separator: "; ")
            let reason = runSnapshot.composeService == nil
                ? "a credential is connected and the project's own files do not give the same commands now"
                : "a credential is connected and ASTRA does not run a Compose project's commands beside one"
            return ("ASTRA did not run the container setup and start commands saved with this task, because \(reason). "
                + (setup.isEmpty ? "" : "Its setup is: \(commands). If a tool or package the work needs is missing, run that first. ")
                + "If the work needs a service the start commands start, look in the project's container definition and start only that.")
                .replacingOccurrences(of: "\n", with: " ")
        }
        guard !setup.isEmpty else { return nil }
        return "ASTRA runs the project's container setup commands when it first makes the container. Do not repeat them unless a package is missing or a dependency file changed since; then use the project's own command."
    }

    private static func readOnlyInputGuidance(
        for environment: WorkspaceExecutionEnvironment
    ) -> String? {
        guard environment.isContainerized else { return nil }
        let mappings = environment.mounts
            .filter { $0.role == .additionalPath && $0.access == .readOnly }
            .sorted {
                ($0.containerPath, $0.hostPath) < ($1.containerPath, $1.hostPath)
            }
        guard !mappings.isEmpty else { return nil }
        let lines = mappings.map { "- \($0.hostPath) -> \($0.containerPath) (read-only)" }
        return """
        Docker read-only input path mapping:
        \(lines.joined(separator: "\n"))
        When the provider or a workspace tool runs inside Docker, read these inputs through the container paths above; host paths are not available inside the container. Do not edit these inputs.
        """
    }
}
