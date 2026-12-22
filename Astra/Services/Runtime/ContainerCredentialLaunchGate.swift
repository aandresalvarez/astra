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
    /// The task itself decides, and the copy a launch works on follows it: a
    /// request made before the answer still carries what was true then.
    static func keepDeclinedOut(task: AgentTask, launchTask: AgentTask?, homeDirectoryPath: String) {
        let declined = isDeclined(DockerExecutionPlanner.resolveEnvironment(for: task))
        for copy in [task, launchTask].compactMap({ $0 }) {
            var environment = DockerExecutionPlanner.resolveEnvironment(for: copy)
            guard environment.isContainerized else { continue }
            if declined {
                guard !isDeclined(environment) || reachesGoogleCredential(environment, homeDirectoryPath: homeDirectoryPath)
                else { continue }
                ContainerCredentialTrustService.withhold(
                    from: copy, credentialID: credentialID, declining: true, homeDirectoryPath: homeDirectoryPath
                )
            } else if isDeclined(environment) {
                environment.declinedCredentialIDs?.removeAll { $0 == credentialID }
                copy.executionEnvironmentSnapshotJSON = ExecutionEnvironmentStore.encodeSnapshot(environment) ?? copy.executionEnvironmentSnapshotJSON
            }
        }
    }

    private static func isDeclined(_ environment: WorkspaceExecutionEnvironment) -> Bool {
        environment.declinedCredentialIDs?.contains(credentialID) == true
    }

    /// Whether the container this environment describes would hold the Google
    /// credential: as a connected credential, or through a saved mount that
    /// reaches the same folder under another name.
    static func reachesGoogleCredential(_ environment: WorkspaceExecutionEnvironment, homeDirectoryPath: String) -> Bool {
        !environment.effectiveCredentialProjections.isEmpty
            || environment.mounts.contains { reachesGoogleFolder($0, homeDirectoryPath: homeDirectoryPath) }
    }

    /// Whether a saved mount is the Google credentials folder, lies inside it
    /// or holds it.
    static func reachesGoogleFolder(_ mount: ExecutionEnvironmentMount, homeDirectoryPath: String) -> Bool {
        let folder = ContainerCredentialProject.canonical(
            ExecutionEnvironmentCredentialProjection.defaultGCPADCHostPath(homeDirectory: homeDirectoryPath)
        )
        let path = ContainerCredentialProject.canonical((mount.hostPath as NSString).expandingTildeInPath)
        return path == folder || path.hasPrefix(folder + "/") || folder.hasPrefix(path.hasSuffix("/") ? path : path + "/")
    }

    /// Whether this launch must stop to ask. True also for a credential the
    /// saved environment already carries: an imported workspace, an older
    /// build or the box can have written it there, and none of them is the
    /// person's answer. The environment asked about is the one the launch
    /// works on, which is what the container is made from.
    static func question(
        task: AgentTask,
        launchTask: AgentTask? = nil,
        report: ExecutionEnvironmentCredentialReadinessReport,
        codeDirectory: String,
        modelContext: ModelContext,
        homeDirectoryPath: String,
        fileManager: FileManager
    ) -> ContainerCredentialQuestion? {
        let environment = DockerExecutionPlanner.resolveEnvironment(for: launchTask ?? task)
        guard environment.isContainerized else { return nil }
        let carries = reachesGoogleCredential(environment, homeDirectoryPath: homeDirectoryPath)
        // "Not now" withholds a credential ASTRA would connect. It does not
        // let through one that is already in the plan.
        if isDeclined(environment), !carries { return nil }
        guard carries || connectableGoogleFolder(report: report, homeDirectoryPath: homeDirectoryPath, fileManager: fileManager) != nil
        else { return nil }
        let subject = ContainerCredentialSubject.resolve(environment: environment, checkout: codeDirectory)
        guard !ContainerCredentialTrustService.isTrusted(subject, modelContext: modelContext) else { return nil }
        return ContainerCredentialQuestion(
            subject: subject,
            runsCommands: ContainerCredentialSubject.commandsAreTheProjects(environment, checkout: codeDirectory),
            otherFolders: foldersFromOutside(
                task: launchTask ?? task, environment: environment, checkout: codeDirectory,
                project: subject.project, homeDirectoryPath: homeDirectoryPath
            )
        )
    }

    /// The folders the container would get that belong neither to the project
    /// nor to the task, as the person would name them. A workspace file can
    /// name any folder of this Mac, and this is where the person sees it.
    static func foldersFromOutside(
        task: AgentTask, environment: WorkspaceExecutionEnvironment, checkout: String, project: String, homeDirectoryPath: String
    ) -> [String] {
        let planned = DockerExecutionPlanner.mountPlan(currentDirectory: checkout, environment: environment, task: task)
        let checkout = ContainerCredentialProject.canonical(checkout)
        let taskFolder = ContainerCredentialProject.canonical(TaskWorkspaceAccess(task: task).taskFolder)
        let home = ContainerCredentialProject.canonical(homeDirectoryPath)
        func isInside(_ path: String, _ folder: String) -> Bool { path == folder || path.hasPrefix(folder + "/") }
        var folders: [String] = []
        for mount in planned where !reachesGoogleFolder(mount, homeDirectoryPath: homeDirectoryPath) {
            let path = ContainerCredentialProject.canonical((mount.hostPath as NSString).expandingTildeInPath)
            guard !isInside(path, checkout), !isInside(path, taskFolder), !isInside(path, project),
                  ContainerCredentialProject.identity(ofFolder: path).project != project else { continue }
            let shown = isInside(path, home) && path != home ? "~" + String(path.dropFirst(home.count)) : path
            if !folders.contains(shown) { folders.append(shown) }
        }
        return folders.sorted()
    }

    /// Whether the project's own setup and start commands run beside the
    /// credential in the container this environment describes. Only when the
    /// person said yes for the project, and only the commands the project's
    /// files give now. False without a credential: nothing is left out then,
    /// so there is nothing to turn on.
    static func runsProjectCommands(
        environment: WorkspaceExecutionEnvironment, checkout: String, modelContext: ModelContext?
    ) -> Bool {
        guard environment.isContainerized, let modelContext,
              WorkspaceContainerSpecification.leavesOutProjectCommands(environment),
              ContainerCredentialSubject.commandsAreTheProjects(environment, checkout: checkout) else { return false }
        return ContainerCredentialTrustService.isTrusted(
            ContainerCredentialSubject.resolve(environment: environment, checkout: checkout), modelContext: modelContext
        )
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
            payload: ContainerCredentialTrustEvent(
                kind: .asked, subject: question.subject, runsCommands: question.runsCommands, otherFolders: question.otherFolders
            ), run: run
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
