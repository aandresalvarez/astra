import Foundation
import ASTRACore
import ASTRAModels

/// Runs a validation command where the task's own commands ran: in its
/// container.
///
/// The work was made with that container's tools, so a check elsewhere would
/// answer another question. There is no way from here to this Mac: a command
/// the container cannot run is reported as not run.
struct WorkspaceContainerValidationRunner: Sendable {
    static let timeout: TimeInterval = 300

    var service = WorkspaceContainerService()
    var dockerRuntime: @Sendable () -> DockerRuntimeResolution? = { DockerRuntimeResolver.resolve() }

    enum Place: Equatable {
        case thisMac
        case container(WorkspaceExecutionEnvironment)
        /// There is a record of where the commands ran, and it cannot be read.
        case unreadable
    }

    /// Where a check belongs: where its run worked, whatever the task was
    /// changed to since. A run that does not say is not taken for one on this
    /// Mac. Without a run the task's own environment decides.
    @MainActor
    static func place(task: AgentTask, run: TaskRun?) -> Place {
        let record = run.map { $0.executionEnvironmentSnapshotJSON ?? "" }
            ?? task.executionEnvironmentSnapshotJSON.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
        let environment: WorkspaceExecutionEnvironment
        if let record {
            // `ExecutionEnvironmentStore.decode` reads what it does not know as Host.
            guard let recorded = try? JSONDecoder().decode(WorkspaceExecutionEnvironment.self, from: Data(record.utf8)) else {
                return .unreadable
            }
            environment = recorded
        } else {
            environment = DockerExecutionPlanner.resolveEnvironment(for: task)
        }
        return environment.isContainerized ? .container(environment) : .thisMac
    }

    @MainActor
    func run(
        command: String, workingDirectory: String, environment: WorkspaceExecutionEnvironment, taskID: UUID
    ) async -> ValidationCommandResult {
        // The receipt that names the container before it starts belongs to the
        // owner. Without one, a crash would leave it running and unknown.
        guard let scope = RuntimeSettlementExecutionScope.current, let owner = scope.executionOwner else {
            return Self.notRun("ASTRA could not confirm that it owns this task's container.")
        }
        guard let specification = WorkspaceContainerSpecification(
            environment: environment, currentDirectory: workingDirectory, taskID: taskID,
            runsProjectCommandsBesideCredential: owner.runsContainerProjectCommands(for: environment)
        ) else {
            return Self.notRun("This task's container ends with its agent, so there is none to run the command in.")
        }
        // A copy the run worked in can be gone by a later check. Docker would
        // make an empty folder in its place, and the check would fail in that.
        guard ExecutionEnvironmentPathMapper(mounts: environment.mounts).containerPath(forHostPath: workingDirectory) != nil,
              environment.mounts.filter({ $0.role == .workspace }).allSatisfy({
                  FileManager.default.fileExists(atPath: $0.hostPath)
              }) else {
            return Self.notRun("The folder this run worked in is no longer there, or is not the one to check.")
        }
        // The Docker in use now can be another one, which does not know this
        // container or has one of the same name.
        guard let used = owner.record.runContainer,
              case let context = DockerContextSnapshot(name: "", endpoint: used.endpoint),
              let endpoint = context.localEndpoint else {
            return Self.notRun("ASTRA has no record of the Docker this run's container is in.")
        }
        let resolved = specification.configuration.containerCommand(for: command)
        if let message = resolved.errorMessage { return Self.notRun(message) }

        let child = UUID()
        do { try scope.begin(child) } catch {
            return Self.notRun("The work of this run is not confirmed stopped, or the check was cancelled.")
        }
        // Docker answers for a container, not a process receipt: the hold below
        // stays until Docker confirms the stop, and recovery asks it again.
        defer { scope.didNotLaunch(child) }

        guard let runtime = dockerRuntime(), !runtime.usesEnvironmentLookup else {
            return Self.notRun("Docker was not found on this Mac.")
        }
        let docker = context.pinning(runtime)
        let service = service
        let work = Task.detached {
            await service.runInExistingContainer(
                resolved.command, of: specification, imageID: used.imageID, docker: docker, timeout: Self.timeout
            ) { container, mayRun in
                if mayRun, let refusal = await owner.containerRefusal(for: environment) {
                    throw WorkspaceContainerProblem.credentialRefused(refusal)
                }
                try await owner.holdPreparation(container: container, endpoint: endpoint, mayRun: mayRun)
            }
        }
        // Again, now that there is something to cancel. It throws when the
        // person stopped the run in between.
        do { try scope.begin(child, cancel: { work.cancel() }) } catch { work.cancel() }
        let started = ProcessInfo.processInfo.systemUptime
        let outcome = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
        // Nothing to stop when no container was held: none was started.
        if owner.record.preparationContainers != nil {
            await AgentRuntimeProcessRunner.stopWorkspaceContainer(
                specification.containerName, localEndpoint: endpoint, runtime: runtime, runner: service.runner, owner: owner
            )
        }

        switch outcome {
        case .failure(let problem):
            var result = Self.notRun(problem.localizedDescription)
            result.cancelled = problem == .cancelled
            return result
        case .success(let result):
            return ValidationCommandResult(
                exitCode: result.exitCode.map(Int.init) ?? -1, stdout: result.stdout,
                stderr: result.timedOut ? "Validation command timed out." : result.stderr,
                timedOut: result.timedOut, elapsedTime: ProcessInfo.processInfo.systemUptime - started
            )
        }
    }

    static func notRun(_ reason: String) -> ValidationCommandResult {
        let message = "The check did not run, and nothing was started on this Mac instead. \(reason)"
        return ValidationCommandResult(exitCode: -1, stdout: "", stderr: message, launchError: message, couldNotRun: message)
    }
}
