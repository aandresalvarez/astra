import Foundation
import SwiftData
import ASTRACore
import ASTRAModels
import ASTRAPersistence

/// How the launch of a plain Dockerfile's task asks its image where the
/// project goes. Tests replace it.
struct ContainerImagePathSettlement: Sendable {
    var service = WorkspaceContainerService()
    var connection = LocalDockerConnection()
    var paths: any DockerImageWorkspacePathResolving = DockerImageWorkspacePathService()

    enum Outcome: Equatable, Sendable {
        case found(imageID: String, path: String)
        case failed(WorkspaceContainerProblem)
        /// The checks that follow say what is wrong with Docker.
        case noDocker
    }

    /// Whether the name now belongs to another image, or to none. False when
    /// Docker does not say: the checks that follow tell what is wrong with it.
    func hasChanged(_ specification: WorkspaceContainerSpecification, since known: String) async -> Bool {
        guard case .success(let docker) = await connection.connect(),
              case .success(let found) = await service.imageID(of: specification, docker: docker) else { return false }
        return found != known
    }

    func settle(
        _ specification: WorkspaceContainerSpecification,
        report: @escaping @Sendable (WorkspaceContainerService.Step) async -> Void
    ) async -> Outcome {
        guard let docker = try? await connection.connect().get() else { return .noDocker }
        switch await service.obtainImage(of: specification, docker: docker, report: report) {
        case .failure(let problem): return .failed(problem)
        case .success(let imageID):
            let image = specification.configuration.image
            // By its ID: the name can move to another image meanwhile.
            switch await paths.workspace(inImage: imageID) {
            case .folder(let path): return .found(imageID: imageID, path: path)
            case .noShell: return .failed(.noShell(DockerImagePreparationError.noShell(image).localizedDescription))
            case nil: return .failed(.docker("It could not start \(image) to look at it."))
            }
        }
    }
}

extension AgentRuntimeLaunchPreflight {
    /// A plain Dockerfile does not say where the project goes; its image does.
    /// A task can be sent before that image exists, so its first launch gets
    /// the image and asks, before the mounts and the prompt are made. An image
    /// built again since the task learned its folder is asked again. Nil goes
    /// on with the launch.
    static func settleContainerImagePath(
        task: AgentTask,
        launchTask: AgentTask?,
        run: TaskRun,
        modelContext: ModelContext,
        phase: RunPhase,
        isCancelled: @escaping @Sendable () -> Bool,
        settlement: ContainerImagePathSettlement = .init()
    ) async -> AgentRuntimeLaunchPreflightResult? {
        // What the queue admitted: the live task's choice can change while it
        // waits, and the launch mounts this copy.
        let launched = launchTask ?? task
        let environment = DockerExecutionPlanner.resolveEnvironment(for: launched)
        guard environment.kind == .dockerfile, let workspace = task.workspace,
              case .success(let request)? = WorkspaceContainerPreparer.request(for: environment, workspace: workspace, task: launched)
        else { return nil }
        if let known = environment.imageDigest, !environment.awaitsImagePath {
            guard await settlement.hasChanged(request.specification, since: known) else { return nil }
        }
        let image = request.specification.configuration.image
        func record(_ event: WorkspaceContainerPreparationEvent) {
            modelContext.insert(TaskEvent.structuredPayloadEvent(
                task: task, eventType: WorkspaceContainerPreparationEvent.eventType, payload: event, run: run
            ))
        }

        let started = Date()
        var announced = false
        let (steps, stream) = AsyncStream.makeStream(of: WorkspaceContainerService.Step.self)
        let work = Task.detached {
            defer { stream.finish() }
            return await settlement.settle(request.specification) { stream.yield($0) }
        }
        // Stopping the task has no hold on this work, so it is asked about.
        let watch = Task.detached {
            while !Task.isCancelled {
                if isCancelled() { return work.cancel() }
                try? await Task.sleep(for: .milliseconds(300))
            }
        }
        let outcome = await withTaskCancellationHandler {
            for await step in steps {
                announced = true
                record(.init(step, image: image))
            }
            return await work.value
        } onCancel: { work.cancel() }
        watch.cancel()
        // The launch settles its own cancellation right after this.
        guard !isCancelled(), !Task.isCancelled, !task.isDeleted, task.status != .cancelled else { return nil }

        let seconds = Int(Date().timeIntervalSince(started).rounded())
        switch outcome {
        case .noDocker, .failed(.cancelled): return nil
        case .found(let imageID, let path):
            if announced { record(.init(stage: .ready, image: image, seconds: seconds)) }
            // The live task learns it only while it still has this container.
            for target in launched === task ? [task] : [launched, task] {
                var settled = DockerExecutionPlanner.resolveEnvironment(for: target)
                guard settled.id == environment.id, settled.image == environment.image,
                      settled.imageDigest == environment.imageDigest else { continue }
                settled.containerWorkingDirectory = path
                settled.imageDigest = imageID
                target.executionEnvironmentSnapshotJSON = ExecutionEnvironmentStore.encodeSnapshot(settled)
            }
            run.executionEnvironmentSnapshotJSON = launched.executionEnvironmentSnapshotJSON
            WorkspacePersistenceCoordinator.saveAndAutoExport(workspace: workspace, modelContext: modelContext)
            return nil
        case .failed(let problem):
            let message = problem.localizedDescription
            record(.init(stage: .failed, image: image, seconds: seconds, detail: message))
            finishPreLaunchFailure(
                task: task, run: run, modelContext: modelContext, reason: problem.stopReason, payload: message
            )
            return AgentRuntimeLaunchPreflightResult(
                status: .dockerImageAvailabilityFailed, phase: phase, reason: problem.stopReason, detail: message,
                auditFields: ["container_image": image, "environment_id": environment.id]
            )
        }
    }

    /// Ends a run the person stopped before its provider started.
    static func settleStop(task: AgentTask, run: TaskRun, modelContext: ModelContext) {
        guard run.status == .running || task.status != .cancelled else { return }
        TaskRunLifecycleService.cancelTask(task, modelContext: modelContext, source: .userAction)
        WorkspacePersistenceCoordinator.saveAndAutoExport(workspace: task.workspace, modelContext: modelContext)
    }
}
