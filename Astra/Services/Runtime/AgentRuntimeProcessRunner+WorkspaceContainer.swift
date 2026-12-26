import Foundation
import SwiftData
import ASTRACore
import ASTRAModels
import ASTRAPersistence

/// What ASTRA tells the person while it prepares a task's container. Recorded
/// only for steps that can take minutes; a container that is ready is silent.
struct WorkspaceContainerPreparationEvent: Codable, Equatable, Sendable {
    enum Stage: String, Codable, Sendable {
        case building
        case buildingFeatures = "building_features"
        case downloading
        case featureNeeds = "feature_needs"
        case settingUp = "setting_up"
        case setupSkipped = "setup_skipped"
        case startFailed = "start_failed"
        case startSkipped = "start_skipped"
        case composeStartSkipped = "compose_start_skipped"
        case userMissing = "user_missing"
        case serviceFailed = "service_failed"
        case ready
        case failed
        /// A draft follows its project's container files.
        case definitionChanged = "definition_changed"
    }

    static let eventType: TaskEventType = "container.preparation"

    var stage: Stage
    var image: String
    var seconds: Int?
    /// The user a definition names, or what a step that failed printed.
    var detail: String?

    var text: String {
        switch stage {
        case .building: return "Building the project's container image. The first time can take several minutes."
        case .buildingFeatures:
            return "Building the project's container image with its dev container features, using the build tool at \(detail ?? "an unknown path"). "
                + "The first time can take several minutes."
        case .downloading: return "Downloading the container image \(image)."
        case .featureNeeds:
            return "Parts of this container's image ask for what ASTRA does not give a container. They are installed and may not work."
                + (detail.map { "\n\($0)" } ?? "")
        case .settingUp: return "Running the project's container setup. This happens once, when the task's container is made."
        case .setupSkipped:
            return "The project's container setup could not run, because this run may only read the project. Some tools may be missing."
        case .startFailed:
            return "One of the project's start commands failed, and the work goes on without it.\(detail.map { "\n\($0)" } ?? "")"
        case .startSkipped:
            return "ASTRA did not run the setup and start commands saved with this task beside your Google credential, "
                + "because the project's own files do not give the same commands now. They can still be run as part of the work; "
                + "until then some tools may be missing. To have ASTRA run them, move the task to the project's current container "
                + "in the Environment box.\(detail.map { "\n\($0)" } ?? "")"
        case .composeStartSkipped:
            return "ASTRA does not run a Compose project's setup and start commands beside your Google credential. "
                + "They can still be run as part of the work; until then some tools may be missing.\(detail.map { "\n\($0)" } ?? "")"
        case .userMissing:
            return "The project asks for the container user \(detail ?? ""), which its image does not have. Commands run as the image's own user."
        case .serviceFailed:
            return "A service the project runs beside its container did not come up, and the work goes on without it.\(detail.map { "\n\($0)" } ?? "")"
        case .ready: return "Container ready\(seconds.map { " after \(Self.duration($0))" } ?? "")."
        case .failed: return "The project's container could not be prepared."
        case .definitionChanged: return "The project's container files changed. This task now uses the container they define."
        }
    }

    /// Nil for one the conversation does not show: a failure is already there
    /// as the run's own error.
    static func visibleText(payload: String) -> String? {
        guard let event = try? JSONDecoder().decode(Self.self, from: Data(payload.utf8)), event.stage != .failed else { return nil }
        return event.text
    }

    private static func duration(_ seconds: Int) -> String {
        seconds < 60 ? "\(max(1, seconds)) s" : "\(seconds / 60) min \(seconds % 60) s"
    }
}

extension WorkspaceContainerPreparationEvent {
    init(_ step: WorkspaceContainerService.Step, image: String) {
        switch step {
        case .building: self.init(stage: .building, image: image)
        case .buildingFeatures(let tool): self.init(stage: .buildingFeatures, image: image, detail: tool)
        case .downloading: self.init(stage: .downloading, image: image)
        case .featureNeeds(let needs):
            self.init(stage: .featureNeeds, image: image, detail: needs.map { "\($0.item): \($0.reason)" }.joined(separator: "\n"))
        case .settingUp: self.init(stage: .settingUp, image: image)
        case .setupSkipped: self.init(stage: .setupSkipped, image: image)
        case .startFailed(let command, let output, _):
            let reason = output.split(separator: "\n").last.map(String.init) ?? ""
            self.init(stage: .startFailed, image: image, detail: "`\(command)`: \(reason)")
        case .startSkipped(let commands, let fromCompose):
            self.init(stage: fromCompose ? .composeStartSkipped : .startSkipped, image: image, detail: commands.map { "`\($0)`" }.joined(separator: "\n"))
        case .userMissing(let user): self.init(stage: .userMissing, image: image, detail: user)
        case .downloadingService(let image): self.init(stage: .downloading, image: image)
        case .serviceFailed(let service, let detail): self.init(stage: .serviceFailed, image: image, detail: "\(service): \(detail)")
        }
    }
}

extension WorkspaceContainerPreparationEvent {
    /// Whether the task was already told that this start command fails. Its
    /// output can differ each time, so only the command counts.
    func repeatsStartFailure(in payloads: [String]) -> Bool {
        guard let command = Self.startCommand(detail) else { return false }
        return payloads.contains { payload in
            guard let earlier = try? JSONDecoder().decode(Self.self, from: Data(payload.utf8)), earlier.stage == .startFailed else { return false }
            return Self.startCommand(earlier.detail) == command
        }
    }

    /// Whether the task was already told exactly this.
    func isRepeated(in payloads: [String]) -> Bool {
        payloads.contains { payload in
            guard let earlier = try? JSONDecoder().decode(Self.self, from: Data(payload.utf8)) else { return false }
            return earlier.stage == stage && earlier.detail == detail
        }
    }

    private static func startCommand(_ detail: String?) -> String? { detail?.components(separatedBy: "`: ").first }
}

extension AgentRuntimeProcessRunner {
    /// Why nothing may be started from this plan: it carries a credential for
    /// a project the person did not say yes to, or could write that yes
    /// itself. Checked before any container
    /// is made from the plan, whichever side the provider runs on. A launch
    /// with no owner has no task whose person could have answered.
    @MainActor
    func containerCredentialBlock(
        for plan: AgentRuntimeProcessLaunchPlan, context: AgentRuntimeProcessLaunchContext
    ) -> AgentProcessResult? {
        let environment = plan.executionEnvironment
        let refusal: String?
        let answersFolder: String?
        if let executionOwner {
            answersFolder = executionOwner.writableAnswersFolder(in: environment)
        } else {
            answersFolder = ContainerCredentialLaunchGate.writableAnswersFolder(in: environment, modelContext: nil)
        }
        if let answersFolder {
            refusal = ContainerCredentialLaunchGate.answersFolderRefusal(answersFolder)
        } else if let executionOwner {
            refusal = executionOwner.containerCredentialRefusal(for: environment)
        } else {
            refusal = ContainerCredentialLaunchGate.refusal(environment: environment, taskID: nil, checkout: "", modelContext: nil)
        }
        guard let refusal else { return nil }
        ContainerCredentialTrustService.audit(
            answersFolder == nil ? "trust_missing_at_container" : "trust_folder_writable", subject: .resolve(environment: environment, checkout: context.workspacePath),
            taskID: context.taskSnapshot.id, level: .error
        )
        return AgentProcessResult(
            exitCode: -1, error: refusal, runtimeStopReason: ContainerCredentialTrustEvent.refusedStopReason, runtimeStopMessage: refusal
        )
    }

    /// Makes the container the launch plan describes ready. Nil lets the
    /// provider start; otherwise why it must not.
    @MainActor
    func prepareWorkspaceContainer(
        for plan: AgentRuntimeProcessLaunchPlan,
        context: AgentRuntimeProcessLaunchContext
    ) async -> AgentProcessResult? {
        let taskID = context.taskSnapshot.id
        if let block = containerCredentialBlock(for: plan, context: context) { return block }
        guard let specification = WorkspaceContainerSpecification(
            environment: plan.executionEnvironment, currentDirectory: context.workspacePath, taskID: taskID,
            runsProjectCommandsBesideCredential: executionOwner?.runsContainerProjectCommands(for: plan.executionEnvironment) ?? false
        ), let runtime = dockerRuntimeProvider(), !runtime.usesEnvironmentLookup else { return nil }
        let docker = DockerContextSnapshot(name: "", endpoint: context.executionPolicy.localDockerEndpoint).pinning(runtime)
        let image = specification.configuration.image
        let started = Date()
        var announced = false
        func record(_ event: WorkspaceContainerPreparationEvent) {
            announced = true
            executionOwner?.insertEvent(WorkspaceContainerPreparationEvent.eventType, payload: event)
        }

        let (steps, stream) = AsyncStream.makeStream(of: WorkspaceContainerService.Step.self)
        let service = workspaceContainerService
        let owner = executionOwner
        let endpoint = context.executionPolicy.localDockerEndpoint
        let environment = plan.executionEnvironment
        let work = Task.detached {
            defer { stream.finish() }
            return await service.prepare(specification, docker: docker, hold: { container, mayRun in
                if mayRun, let refusal = await owner?.containerCredentialRefusal(for: environment) {
                    throw WorkspaceContainerProblem.credentialRefused(refusal)
                }
                try await owner?.holdPreparation(container: container, endpoint: endpoint, mayRun: mayRun)
            }, report: { stream.yield($0) })
        }
        workspaceContainerPreparation = work
        defer { workspaceContainerPreparation = nil }
        let result = await withTaskCancellationHandler {
            for await step in steps {
                let event = WorkspaceContainerPreparationEvent(step, image: image)
                // Said once, not again with every message.
                @MainActor func saved() -> [String] { owner?.savedPayloads(WorkspaceContainerPreparationEvent.eventType) ?? [] }
                if case .startFailed(_, _, isNew: false) = step, event.repeatsStartFailure(in: saved()) { continue }
                if case .startSkipped = step, event.isRepeated(in: saved()) { continue }
                if case .serviceFailed = step, event.isRepeated(in: saved()) { continue }
                if case .featureNeeds = step, event.isRepeated(in: saved()) { continue }
                record(event)
            }
            return await work.value
        } onCancel: { work.cancel() }

        let seconds = Int(Date().timeIntervalSince(started).rounded())
        var fields = [
            "source": "workspace_container", "container_name": specification.containerName, "container_image": image,
            "seconds": String(format: "%.1f", Date().timeIntervalSince(started)),
            "volume_count": String(specification.volumes.count), "run_id": context.runID?.uuidString ?? ""
        ]
        switch result {
        case .success(let imageID):
            executionOwner?.recordContainer(.init(endpoint: endpoint, imageID: imageID), environment: environment)
            if announced { record(.init(stage: .ready, image: image, seconds: seconds)) }
            fields["result"] = "container_ready"
            AppLogger.audit(.executionEnvironmentChanged, category: "Worker", taskID: taskID, fields: fields)
            return nil
        case .failure(let problem):
            // It may be half ready, and this run will not use it.
            await stopWorkspaceContainer(specification.containerName, localEndpoint: context.executionPolicy.localDockerEndpoint)
            fields["result"] = problem.stopReason
            AppLogger.audit(.executionEnvironmentChanged, category: "Worker", taskID: taskID, fields: fields, level: .error)
            guard problem != .cancelled else { return Self.cancelledHomeLaunch }
            let message = problem.localizedDescription
            record(.init(stage: .failed, image: image, seconds: seconds, detail: message))
            return AgentProcessResult(
                exitCode: -1, error: message, runtimeStopReason: problem.stopReason, runtimeStopMessage: message
            )
        }
    }

    /// Stops the container of a run whose provider never started. One that did
    /// start leaves a stop proof, and its container was stopped before that.
    @MainActor
    func endingUnusedWorkspaceContainer(
        _ result: AgentProcessResult, plan: AgentRuntimeProcessLaunchPlan, taskID: UUID, localEndpoint: String?
    ) async -> AgentProcessResult {
        plan.workspaceCommandRelay?.stop()
        if result.executionStopProof == nil,
           let name = DockerWorkspaceMCPProjection.containerName(for: plan.executionEnvironment, taskID: taskID) {
            await stopWorkspaceContainer(name, localEndpoint: localEndpoint)
        }
        return result
    }

    @MainActor
    private func stopWorkspaceContainer(_ name: String, localEndpoint: String?) async {
        guard let runtime = dockerRuntimeProvider(), !runtime.usesEnvironmentLookup else { return }
        await Self.stopWorkspaceContainer(
            name, localEndpoint: localEndpoint, runtime: runtime, runner: workspaceContainerService.runner, owner: executionOwner
        )
    }

    /// Stops a container that project code may still run in. The owner's hold
    /// on it ends only with Docker's answer; without one, recovery asks again.
    @MainActor
    static func stopWorkspaceContainer(
        _ name: String, localEndpoint: String?, runtime: DockerRuntimeResolution, runner: any BinaryRunner, owner: RuntimeExecutionOwner?
    ) async {
        let outcome = await DockerWorkspaceContainerStop(runner: runner)
            .stop(containerName: name, dockerRuntime: runtime, localEndpoint: localEndpoint)
        if outcome != .unconfirmed { try? owner?.holdPreparation(container: name, endpoint: localEndpoint, mayRun: false) }
        var cleanup = WorkspaceContainerCleanup(runner: runner)
        let docker = DockerContextSnapshot(name: "", endpoint: localEndpoint).pinning(runtime)
        cleanup.localDocker = { docker }
        cleanup.runtime = { runtime }
        owner?.confirmPreparationLater(cleanup)
    }
}
