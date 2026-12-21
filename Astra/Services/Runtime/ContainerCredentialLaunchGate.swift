import Foundation
import SwiftData
import ASTRACore
import ASTRAModels
import ASTRAPersistence

/// Stands between a launch and a credential in the project's container. A
/// project's own image and setup decide which programs exist there, and one of
/// them could read what is connected, so the person is asked once per project
/// before the first connection. Asked at every permission level: this decides
/// whether a project's code may hold a credential, not what the agent does.
@MainActor
enum ContainerCredentialLaunchGate {
    private static let credentialID = ExecutionEnvironmentCredentialProjection.gcpADCID

    /// The Google credentials folder a launch connects on its own, or nil when
    /// it would not: nothing asks for it, or this Mac does not have it.
    static func connectableGoogleFolder(
        report: ExecutionEnvironmentCredentialReadinessReport, homeDirectoryPath: String, fileManager: FileManager
    ) -> String? {
        guard report.requiredProjectionIDs.contains(credentialID) else { return nil }
        switch report.state {
        case .hostCredentialAvailableButNotProjected, .pinnedTaskSnapshotMissingProjection, .projectedButHostCredentialMissing:
            break
        case .notRequired, .requiredButHostCredentialMissing, .ready, .failed:
            return nil
        }
        let folder = ExecutionEnvironmentCredentialProjection.defaultGCPADCHostPath(homeDirectory: homeDirectoryPath)
        let file = (folder as NSString).appendingPathComponent(ExecutionEnvironmentCredentialProjection.gcpADCFileName)
        var isDirectory = ObjCBool(false)
        guard fileManager.fileExists(atPath: file, isDirectory: &isDirectory), !isDirectory.boolValue else { return nil }
        return folder
    }

    /// A task whose person said "not now" gets no credential, whatever its
    /// saved environment carries. Runs before anything reads that environment.
    static func keepDeclinedOut(task: AgentTask, launchTask: AgentTask?) {
        for task in [task, launchTask].compactMap({ $0 }) {
            let environment = DockerExecutionPlanner.resolveEnvironment(for: task)
            guard environment.isContainerized,
                  environment.declinedCredentialIDs?.contains(credentialID) == true,
                  environment.effectiveCredentialProjections.contains(where: { $0.id == credentialID }) else { continue }
            ContainerCredentialTrustService.withhold(from: task, credentialID: credentialID, declining: true)
        }
    }

    /// Whether this launch must stop to ask. True also for a credential the
    /// saved environment already carries: an imported workspace, an older
    /// build or the box can have written it there, and none of them is the
    /// person's answer.
    static func question(
        task: AgentTask,
        report: ExecutionEnvironmentCredentialReadinessReport,
        codeDirectory: String,
        modelContext: ModelContext,
        homeDirectoryPath: String,
        fileManager: FileManager
    ) -> ContainerCredentialQuestion? {
        let environment = DockerExecutionPlanner.resolveEnvironment(for: task)
        guard environment.isContainerized, environment.declinedCredentialIDs?.contains(credentialID) != true else { return nil }
        let carries = !environment.effectiveCredentialProjections.isEmpty
        guard carries || connectableGoogleFolder(report: report, homeDirectoryPath: homeDirectoryPath, fileManager: fileManager) != nil
        else { return nil }
        let subject = ContainerCredentialSubject.resolve(environment: environment, checkout: codeDirectory)
        return ContainerCredentialTrustService.isTrusted(subject, modelContext: modelContext)
            ? nil : ContainerCredentialQuestion(subject: subject)
    }

    /// Stops the run before anything is mounted and leaves the question on the
    /// task. Either answer starts the run again.
    static func ask(
        _ question: ContainerCredentialQuestion,
        task: AgentTask,
        run: TaskRun,
        runtime: AgentRuntimeID,
        modelContext: ModelContext,
        phase: RunPhase
    ) -> AgentRuntimeLaunchPreflightResult {
        modelContext.insert(TaskEvent.structuredPayloadEvent(
            task: task, eventType: ContainerCredentialTrustEvent.eventType,
            payload: ContainerCredentialTrustEvent(kind: .asked, subject: question.subject), run: run
        ))
        AgentRuntimeCapabilityBlockRecorder.apply(
            TaskRuntimeCompatibilityLaunchBlock(
                stopReason: ContainerCredentialTrustEvent.stopReason,
                title: ContainerCredentialQuestion.title,
                message: question.summary,
                remediation: "Answer the question in this task and the run starts again.",
                missingCapabilities: [],
                suggestedRuntime: nil
            ),
            runtime: runtime, task: task, run: run, modelContext: modelContext, phase: phase,
            kind: .policyDiagnostic,
            eventText: "ASTRA stopped before starting, to ask whether your Google credential may be connected to this project's container."
        )
        ContainerCredentialTrustService.audit("trust_asked", subject: question.subject, taskID: task.id)
        return AgentRuntimeLaunchPreflightResult(
            status: .credentialProjectionFailed, phase: phase, reason: ContainerCredentialTrustEvent.stopReason,
            detail: ContainerCredentialQuestion.title,
            auditFields: ["source": "container_credential_trust", "phase": phase.rawValue, "result": "asked"]
        )
    }

    /// The last check, where the container is made: a plan that mounts a
    /// credential for a project the person did not say yes to. The preflight
    /// above should make this unreachable; it is here so that a path around
    /// the preflight fails closed.
    static func refusal(
        environment: WorkspaceExecutionEnvironment, checkout: String, modelContext: ModelContext?
    ) -> String? {
        guard environment.isContainerized, !environment.effectiveCredentialProjections.isEmpty else { return nil }
        if let modelContext,
           ContainerCredentialTrustService.isTrusted(
               ContainerCredentialSubject.resolve(environment: environment, checkout: checkout), modelContext: modelContext
           ) { return nil }
        return "ASTRA did not start this project's container, because it would have held your Google credential and you were not asked first. Retry the task."
    }
}
