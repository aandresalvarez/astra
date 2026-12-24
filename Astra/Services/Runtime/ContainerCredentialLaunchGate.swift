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
    private nonisolated static let credentialID = ExecutionEnvironmentCredentialProjection.gcpADCID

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

    /// The container of a task whose person said "not now" gets no credential, whatever its
    /// saved environment carries. Runs before anything reads that environment.
    /// The task itself decides, and the copy a launch works on follows it: a
    /// request made before the answer still carries what was true then.
    static func keepDeclinedOut(task: AgentTask, launchTask: AgentTask?, homeDirectoryPath: String) {
        let live = DockerExecutionPlanner.resolveEnvironment(for: task)
        let declined = live.declines(credentialID, for: task.id)
        for copy in [task, launchTask].compactMap({ $0 }) {
            var environment = DockerExecutionPlanner.resolveEnvironment(for: copy)
            guard environment.isContainerized else { continue }
            if declined {
                // The folders too: the copy may name another one, or none.
                if copy !== task {
                    environment.keepDeclines(of: live, for: task.id)
                    copy.executionEnvironmentSnapshotJSON = ExecutionEnvironmentStore.encodeSnapshot(environment) ?? copy.executionEnvironmentSnapshotJSON
                }
                guard reachesGoogleCredential(environment, homeDirectoryPath: homeDirectoryPath) else { continue }
                ContainerCredentialTrustService.withhold(
                    from: copy, credentialID: credentialID, declining: true, homeDirectoryPath: homeDirectoryPath
                )
            } else if environment.declines(credentialID, for: copy.id) {
                environment.allowAgain(credentialID)
                copy.executionEnvironmentSnapshotJSON = ExecutionEnvironmentStore.encodeSnapshot(environment) ?? copy.executionEnvironmentSnapshotJSON
            }
        }
    }

    /// Whether the container this environment describes would hold the Google
    /// credential: as a connected credential, or through a mount that reaches
    /// the same folder under another name. A saved environment names only some
    /// of its mounts; ask with the planned ones to know what a launch gets.
    nonisolated static func reachesGoogleCredential(
        _ environment: WorkspaceExecutionEnvironment,
        homeDirectoryPath: String = FileManager.default.homeDirectoryForCurrentUser.path
    ) -> Bool {
        if !environment.effectiveCredentialProjections.isEmpty { return true }
        guard !environment.mounts.isEmpty else { return false }
        // A folder that would hold the credential holds nothing to read while
        // this Mac has none.
        let folders = googleFolders(environment, homeDirectoryPath: homeDirectoryPath)
            .filter { FileManager.default.fileExists(atPath: $0) }
        return environment.mounts.contains { reaches($0, anyOf: folders) }
    }

    /// The Google credentials folders of this environment: this Mac user's
    /// own, and any other its connected credential names or named before the
    /// person said no. An imported environment can name one elsewhere.
    nonisolated static func googleFolders(
        _ environment: WorkspaceExecutionEnvironment, homeDirectoryPath: String
    ) -> [String] {
        let named = environment.effectiveCredentialProjections.filter { $0.id == credentialID }.map(\.hostPath)
        let own = ExecutionEnvironmentCredentialProjection.defaultGCPADCHostPath(homeDirectory: homeDirectoryPath)
        return Set(([own] + named + (environment.declinedCredentialFolders ?? [])).map(ContainerCredentialProject.canonical)).sorted()
    }

    /// Whether a mount is one of the folders, lies inside one or holds one.
    nonisolated static func reaches(_ mount: ExecutionEnvironmentMount, anyOf folders: [String]) -> Bool {
        let path = canonicalPath(mount)
        return folders.contains { isInside(path, $0) || isInside($0, path) }
    }

    /// Whether a mount shows nothing but this Mac user's own Google
    /// credentials folder, or a part of it. One that holds the folder also shows what lies beside it.
    private nonisolated static func isOnlyGoogleFolder(_ mount: ExecutionEnvironmentMount, homeDirectoryPath: String) -> Bool {
        isInside(canonicalPath(mount), ContainerCredentialProject.canonical(
            ExecutionEnvironmentCredentialProjection.defaultGCPADCHostPath(homeDirectory: homeDirectoryPath)
        ))
    }

    private nonisolated static func canonicalPath(_ mount: ExecutionEnvironmentMount) -> String {
        ContainerCredentialProject.canonical((mount.hostPath as NSString).expandingTildeInPath)
    }

    private nonisolated static func isInside(_ path: String, _ folder: String) -> Bool {
        path == folder || path.hasPrefix(folder.hasSuffix("/") ? folder : folder + "/")
    }

    /// What a container gets once the person said "not now": no mount that
    /// reaches the credential, wherever the plan took it from. A workspace's
    /// folders are planned on every launch, so taking them out of the saved
    /// environment is not enough. The checkout stays, since there is no
    /// container without it; `stopForDeclinedCheckout` stops a launch whose
    /// checkout holds the credential.
    nonisolated static func keepingDeclinedOut(
        _ mounts: [ExecutionEnvironmentMount], environment: WorkspaceExecutionEnvironment, taskID: UUID,
        currentDirectory: String, homeDirectoryPath: String
    ) -> [ExecutionEnvironmentMount] {
        guard environment.declines(credentialID, for: taskID) else { return mounts }
        let checkout = ContainerCredentialProject.canonical(currentDirectory)
        let folders = googleFolders(environment, homeDirectoryPath: homeDirectoryPath)
        return mounts.filter {
            !reaches($0, anyOf: folders)
                || ContainerCredentialProject.canonical($0.hostPath) == checkout
        }
    }

    /// The inputs among `missing` that the container still has to show
    /// read-only. One that "not now" keeps out is in no mount at all, so there
    /// is nothing of it to protect there; the Mac's own protection of it does
    /// not change. One that a remaining mount still shows stays required.
    nonisolated static func requiredInputs(
        _ missing: [String], in environment: WorkspaceExecutionEnvironment, taskID: UUID,
        homeDirectoryPath: String = FileManager.default.homeDirectoryForCurrentUser.path
    ) -> [String] {
        guard environment.declines(credentialID, for: taskID) else { return missing }
        let folders = googleFolders(environment, homeDirectoryPath: homeDirectoryPath)
        let mounted = environment.mounts.map { ContainerCredentialProject.canonical($0.hostPath) }
        return missing.filter { path in
            let input = ContainerCredentialProject.canonical(path)
            let withheld = ExecutionEnvironmentMount(hostPath: input, containerPath: "/", access: .readOnly, role: .additionalPath)
            return !reaches(withheld, anyOf: folders)
                || mounted.contains { isInside($0, input) || isInside(input, $0) }
        }
    }

    /// Whether this launch must stop to ask. True also for a credential the
    /// saved environment already carries: an imported workspace, an older
    /// build or the box can have written it there, and none of them is the
    /// person's answer. The environment asked about is the one the launch
    /// works on, which is what the container is made from. `inputPaths` are
    /// the files this message attached and the ones the person let the run
    /// read, which the container gets and the task does not keep.
    static func question(
        task: AgentTask,
        launchTask: AgentTask? = nil,
        report: ExecutionEnvironmentCredentialReadinessReport,
        codeDirectory: String,
        modelContext: ModelContext,
        inputPaths: [String] = [],
        homeDirectoryPath: String,
        fileManager: FileManager
    ) -> ContainerCredentialQuestion? {
        let environment = DockerExecutionPlanner.resolveEnvironment(for: launchTask ?? task)
        guard environment.isContainerized else { return nil }
        let carries = reachesGoogleCredential(environment, homeDirectoryPath: homeDirectoryPath)
        var planned = environment
        planned.mounts = DockerExecutionPlanner.mountPlan(
            currentDirectory: codeDirectory, environment: environment, task: launchTask ?? task,
            additionalReadOnlyInputPaths: inputPaths, homeDirectoryPath: homeDirectoryPath
        )
        // "Not now" withholds a credential ASTRA would connect. It does not
        // let through one that is already in the plan.
        if environment.declines(credentialID, for: task.id), !carries { return nil }
        guard carries || connectableGoogleFolder(report: report, homeDirectoryPath: homeDirectoryPath, fileManager: fileManager) != nil
            || reachesGoogleCredential(planned, homeDirectoryPath: homeDirectoryPath)
        else { return nil }
        let subject = ContainerCredentialSubject.resolve(environment: environment, checkout: codeDirectory)
        guard !ContainerCredentialTrustService.isTrusted(subject, modelContext: modelContext) else { return nil }
        return ContainerCredentialQuestion(
            subject: subject,
            runsCommands: ContainerCredentialSubject.commandsAreTheProjects(environment, checkout: codeDirectory),
            otherFolders: foldersFromOutside(
                task: launchTask ?? task, planned: planned.mounts, checkout: codeDirectory,
                project: subject.project, homeDirectoryPath: homeDirectoryPath
            )
        )
    }

    /// The folders the container would get that belong neither to the project
    /// nor to the task, as the person would name them. A workspace file can
    /// name any folder of this Mac, and this is where the person sees it.
    static func foldersFromOutside(
        task: AgentTask, planned: [ExecutionEnvironmentMount], checkout: String, project: String, homeDirectoryPath: String
    ) -> [String] {
        let checkout = ContainerCredentialProject.canonical(checkout)
        let taskFolder = ContainerCredentialProject.canonical(TaskWorkspaceAccess(task: task).taskFolder)
        let home = ContainerCredentialProject.canonical(homeDirectoryPath)
        var folders: [String] = []
        for mount in planned where !isOnlyGoogleFolder(mount, homeDirectoryPath: homeDirectoryPath) {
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
        runsProjectCommands(
            environment: environment, checkout: checkout, answers: modelContext.map(ContainerCredentialTrustStore.init(for:))
        )
    }

    static func runsProjectCommands(
        environment: WorkspaceExecutionEnvironment, checkout: String, answers: ContainerCredentialTrustStore?,
        homeDirectoryPath: String = FileManager.default.homeDirectoryForCurrentUser.path
    ) -> Bool {
        guard environment.isContainerized, let answers,
              WorkspaceContainerSpecification.leavesOutProjectCommands(environment, homeDirectoryPath: homeDirectoryPath),
              ContainerCredentialSubject.commandsAreTheProjects(environment, checkout: checkout) else { return false }
        return answers.holds(ContainerCredentialSubject.resolve(environment: environment, checkout: checkout))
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

    /// Stops a task whose person said "not now" when the folder it works in
    /// holds the credential. Before the launch isolates the task: a copy of
    /// the folder is another folder, which nothing after this would recognize.
    static func stopForDeclinedCheckout(
        task: AgentTask, launchTask: AgentTask?, run: TaskRun, codeDirectory: String, modelContext: ModelContext,
        phase: RunPhase, homeDirectoryPath: String
    ) -> AgentRuntimeLaunchPreflightResult? {
        var environment = DockerExecutionPlanner.resolveEnvironment(for: launchTask ?? task)
        guard environment.declines(credentialID, for: task.id) else { return nil }
        environment.mounts = [.init(hostPath: codeDirectory, containerPath: "/workspace", access: .readWrite, role: .workspace)]
        guard let message = refusal(
            environment: environment, taskID: task.id, checkout: codeDirectory, modelContext: modelContext,
            homeDirectoryPath: homeDirectoryPath
        ) else { return nil }
        let reason = ContainerCredentialTrustEvent.refusedStopReason
        AgentRuntimeLaunchPreflight.finishPreLaunchFailure(
            task: task, run: run, modelContext: modelContext, reason: reason, payload: message
        )
        return AgentRuntimeLaunchPreflightResult(
            status: .credentialProjectionFailed, phase: phase, reason: reason, detail: message,
            auditFields: ["source": "container_credential_trust", "phase": phase.rawValue, "result": "refused"]
        )
    }

    /// The last check, where the container is made: a plan that holds the
    /// credential, connected or through any mount, for a project the person
    /// did not say yes to. The preflight above should make this unreachable;
    /// it is here so that a path around the preflight fails closed.
    static func refusal(
        environment: WorkspaceExecutionEnvironment, taskID: UUID?, checkout: String, modelContext: ModelContext?,
        homeDirectoryPath: String = FileManager.default.homeDirectoryForCurrentUser.path
    ) -> String? {
        guard environment.isContainerized, reachesGoogleCredential(environment, homeDirectoryPath: homeDirectoryPath) else { return nil }
        // The task's own answer comes first: another task of the project may
        // have said yes since.
        if let taskID, environment.declines(credentialID, for: taskID) {
            return "ASTRA did not start this project's container. You chose not to connect your Google credential, and the folder this task works in holds it, so it cannot be left out. Run the task on this Mac instead, or start a new task and connect the credential."
        }
        if let modelContext,
           ContainerCredentialTrustService.isTrusted(
               ContainerCredentialSubject.resolve(environment: environment, checkout: checkout), modelContext: modelContext
           ) { return nil }
        return "ASTRA did not start this project's container, because it would have held your Google credential and this project has no Connect from you. Retry the task and ASTRA asks first."
    }

    // MARK: - The folder that keeps the answers

    /// A folder this container could write to that holds, is or lies in the
    /// one the person's answers are kept in, or that holds ASTRA's database.
    /// A program that can write there can write its own yes, so no container
    /// gets it, with or without a credential. ASTRA's other folders stay
    /// allowed: the copy a task works in is one of them.
    static func writableAnswersFolder(
        in environment: WorkspaceExecutionEnvironment, modelContext: ModelContext?
    ) -> String? {
        guard environment.isContainerized else { return nil }
        var kept: [String]
        if let modelContext {
            kept = [ContainerCredentialTrustStore(for: modelContext).directory.path]
            for store in modelContext.container.configurations where !store.isStoredInMemoryOnly {
                kept += ["", "-wal", "-shm"].map { store.url.path + $0 }
            }
        } else {
            let support = AppChannelStoragePaths.applicationSupportDirectory()
            kept = [ContainerCredentialTrustStore.directory(forStoreAt: support.appendingPathComponent("default.store"), applicationSupport: support).path]
        }
        return environment.mounts.first { mount in
            let path = canonicalPath(mount)
            return mount.access == .readWrite && kept.contains { reaches(path, $0) }
        }?.hostPath
    }

    static func answersFolderRefusal(_ folder: String) -> String {
        "ASTRA did not start this project's container. It could write to \(folder), where ASTRA keeps its own data and your answers about credentials. Remove that folder from the workspace or from its container settings, or run the task on this Mac."
    }

    /// Whether a container given `folder` could change what `kept` leads to:
    /// the folder is, holds or lies in it, or holds a link on the way to it.
    /// So does one that this Mac cannot place.
    nonisolated static func reaches(_ folder: String, _ kept: String) -> Bool {
        !isPlaced(folder) || holds(folder, kept) || holds(kept, folder)
            || WorkspacePathPresentation.links(onTheWayTo: kept).contains { holds(folder, ($0 as NSString).deletingLastPathComponent) }
    }

    /// Docker has names of its own for the Mac's folders, as `/host_mnt/Users`,
    /// and macOS has forms such as `/.nofollow/Users` that nothing resolves.
    /// Neither starts with a folder that lies at the top of this Mac.
    /// The Mac is asked in the letter case of the path: its disk may tell
    /// `/Users` from `/users`.
    nonisolated static func isPlaced(
        _ folder: String, exists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    ) -> Bool {
        guard let top = resolved(folder).split(separator: "/").first else { return true }
        return !top.hasPrefix(".") && exists("/" + top)
    }

    /// Whether `folder` is `path` or holds it, also when it is a folder of
    /// the Mac's data volume above everything the person has.
    private nonisolated static func holds(_ folder: String, _ path: String) -> Bool {
        let folder = comparable(folder), path = comparable(path)
        return isInside(path, folder) || isInside(dataVolume + path, folder)
    }

    private nonisolated static let dataVolume = "/system/volumes/data"

    /// `resolved` in one letter case, only to compare two paths.
    private nonisolated static func comparable(_ path: String) -> String { resolved(path).lowercased() }

    /// One spelling for a folder that has several, through a link or through
    /// the data volume, in the letter case it was found in. macOS resolves none of them
    /// for a path that does not exist yet, and Docker makes a missing folder,
    /// so `resolvedPath` starts from the part that does exist.
    private nonisolated static func resolved(_ path: String) -> String {
        let resolved = ContainerCredentialProject.canonical(WorkspacePathPresentation.resolvedPath(path))
        return resolved.lowercased().hasPrefix(dataVolume + "/") ? String(resolved.dropFirst(dataVolume.count)) : resolved
    }
}
