import Combine
import Foundation
import ASTRACore
import ASTRAModels
import ASTRAPersistence

/// The container row of the Environment box: where new work in a workspace, a
/// draft, or a task's next retry runs.
///
/// The workspace and the task hold the choice, the project's files say what a
/// container is, and `WorkspaceContainerPreparer` says how far it is. This puts
/// the three together and keeps nothing else.
@MainActor
final class WorkspaceDockerViewModel: ObservableObject {
    /// A Dockerfile's last stage when it has no name.
    static let finalStage = "Final stage"

    /// What the project's files define now, usable or not.
    @Published private(set) var candidates: [DockerWorkspaceCandidate] = []
    @Published private(set) var selectedEnvironment: WorkspaceExecutionEnvironment = .host
    @Published private(set) var isRefreshing = false
    /// What the image composer shows, by workspace. It lives here because the
    /// composer goes away when its box is collapsed and the download does not.
    @Published private(set) var imageRequests: [UUID: ImageRequest] = [:]
    @Published private(set) var imageComposerWorkspaceID: UUID?
    /// The rows, or nil when nothing defines a container. Worked out when
    /// something changes and not while drawing, because it asks about files.
    @Published private(set) var presentation: WorkspaceContainerPresentation?
    /// What the row calls the place in use, for the box's summary.
    @Published private(set) var selectedTitle = "Host"

    enum ImageRequest: Equatable {
        case preparing(String)
        case failed(image: String, reason: String)

        var image: String {
            switch self {
            case .preparing(let image), .failed(let image, _): image
            }
        }
        var isPreparing: Bool { if case .preparing = self { true } else { false } }
    }

    private enum SignIn: Equatable {
        case idle
        case waiting(command: String?)
        case ended(String)
    }

    /// What the container in use gets of this Mac's Google Cloud sign-in.
    private enum GoogleCloudUse {
        case connected
        /// A run that needs it asks the person first, once per project.
        case asksFirst
        case notConnected
    }

    private var stages: [String: [String]] = [:]
    private var credentials: ExecutionEnvironmentCredentialReadinessReport?
    private var hasGoogleCloudFile = false
    private var googleCloudUse: GoogleCloudUse?
    /// The project's own commands do not run beside the credential.
    private var leavesOutCommands = false
    private var signIn = SignIn.idle
    /// Why this container is not allowed to run, whatever Docker says.
    private var refusal: String?
    private var imageRequestTasks: [UUID: Task<Void, Never>] = [:]
    private var isPreparingImage = false
    private var workspace: Workspace?
    private var selectedTask: AgentTask?
    private var request: WorkspaceContainerPreparer.Request?
    private var watching: Set<AnyCancellable> = []
    private let preparer: WorkspaceContainerPreparer
    private let imagePreparer: any DockerImagePreparing
    private let googleCloud: GoogleCloudSignIn
    private let composeReader: any ComposeProjectReading

    init(
        preparer: WorkspaceContainerPreparer? = nil,
        imagePreparer: any DockerImagePreparing = DockerImagePreparationService(),
        googleCloud: GoogleCloudSignIn = GoogleCloudSignIn(),
        composeReader: any ComposeProjectReading = ComposeProjectReader()
    ) {
        // `.shared` belongs to the main actor, and a default argument does not.
        let preparer = preparer ?? .shared
        self.preparer = preparer
        self.imagePreparer = imagePreparer
        self.googleCloud = googleCloud
        self.composeReader = composeReader
        preparer.$states.map { _ in }.merge(with: preparer.$dockerStart.map { _ in })
            // After the change, which is announced just before it is made.
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.preparationChanged() }
            .store(in: &watching)
    }

    // MARK: - Context

    func setup(for workspace: Workspace, selectedTask: AgentTask? = nil, refreshInventory: Bool = true) {
        show(workspace, selectedTask: selectedTask)
        if refreshInventory { Task { await refresh() } }
    }

    /// Shows a workspace without reading its files or asking Docker.
    func show(_ workspace: Workspace, selectedTask: AgentTask? = nil) {
        if self.workspace !== workspace {
            candidates = []
            stages = [:]
            signIn = .idle
        }
        self.workspace = workspace
        self.selectedTask = selectedTask
        syncSelectedEnvironment()
    }

    /// Reads the project's container files and asks Docker how far the
    /// container in use is. With Host selected Docker is left alone.
    func refresh() async {
        guard let workspace else { return }
        isRefreshing = true
        defer { isRefreshing = false }
        let (primaryPath, additionalPaths, compose) = (workspace.primaryPath, workspace.additionalPaths, composeReader)
        let found = await Task.detached(priority: .userInitiated) {
            let found = await DockerWorkspaceDiscoveryService.candidates(
                primaryPath: primaryPath, additionalPaths: additionalPaths, compose: compose
            )
            return (found, Dictionary(found.map { ($0.environment.id, $0.environment.buildStages) }) { first, _ in first })
        }.value
        guard self.workspace === workspace else { return }
        (candidates, stages) = found
        followDefinitions()
        syncSelectedEnvironment()
        prepare()
    }

    /// Changing where it runs is always possible: for a task that already ran
    /// it is about its next retry.
    private var isPinned: Bool { selectedTask.map { $0.status != .draft || !$0.runs.isEmpty } ?? false }

    private func syncSelectedEnvironment() {
        let environment: WorkspaceExecutionEnvironment
        if let selectedTask { environment = DockerExecutionPlanner.resolveEnvironment(for: selectedTask) }
        else { environment = ExecutionEnvironmentStore.decode(workspace?.activeExecutionEnvironmentJSON) }
        if environment != selectedEnvironment { selectedEnvironment = environment }
        request = nil
        refusal = nil
        credentials = nil
        googleCloudUse = nil
        leavesOutCommands = false
        hasGoogleCloudFile = FileManager.default.fileExists(
            atPath: (googleCloudFolder as NSString).appendingPathComponent(ExecutionEnvironmentCredentialProjection.gcpADCFileName)
        )
        defer { present() }
        guard let workspace, environment.isContainerized else { return }
        switch WorkspaceContainerPreparer.request(for: environment, workspace: workspace, task: selectedTask) {
        case .success(let found)?: request = found
        case .failure(let error)?: refusal = error.localizedDescription
        case nil: break
        }
        readCredentials(of: environment, workspace: workspace)
    }

    // MARK: - Preparation

    private var preparation: WorkspaceContainerPreparer.State? { request.flatMap { preparer.states[$0.key] } }

    /// `asked`: the person picked this container just now, or asked to try
    /// again, which prepares it also for a task that already ran. Otherwise
    /// such a task prepares its container when it runs again.
    private func prepare(retrying: Bool = false, asked: Bool = false) {
        guard let request else { return }
        if isPinned, !asked { preparer.look(request, retrying: retrying) } else { preparer.ensure(request, retrying: retrying) }
        settleImagePath()
    }

    private func preparationChanged() {
        settleImagePath()
        present()
    }

    /// A plain Dockerfile's image says where the project goes. The workspace
    /// keeps the answer, so that its next tasks start with it.
    private func settleImagePath() {
        guard let workspace, let request, preparer.states[request.key] == .ready, let answer = preparer.answers[request.key] else { return }
        func settled(_ json: String?) -> WorkspaceExecutionEnvironment? {
            var environment = ExecutionEnvironmentStore.decode(json)
            guard environment.id == request.environment.id, environment.awaitsImagePath else { return nil }
            environment.containerWorkingDirectory = answer.workspacePath
            environment.imageDigest = answer.imageID
            return environment
        }
        var changed = false
        if let environment = settled(workspace.activeExecutionEnvironmentJSON) {
            workspace.activeExecutionEnvironmentJSON = ExecutionEnvironmentStore.encode(environment)
            changed = true
        }
        if let selectedTask, !isPinned, let environment = settled(selectedTask.executionEnvironmentSnapshotJSON) {
            selectedTask.executionEnvironmentSnapshotJSON = ExecutionEnvironmentStore.encodeSnapshot(environment)
            changed = true
        }
        if changed { syncSelectedEnvironment() }
    }

    // MARK: - Definitions

    /// The definitions of the project that can run.
    private var definitions: [WorkspaceExecutionEnvironment] {
        candidates.map(\.environment).filter { $0.isProjectDefinition && $0.image != nil }
    }

    private func current(_ environment: WorkspaceExecutionEnvironment) -> WorkspaceExecutionEnvironment? {
        guard let source = environment.definitionSource else { return nil }
        return definitions.first { $0.definitionSource == source }
    }

    /// New work uses the project's container as its files define it now. A task
    /// that already ran keeps the one it has.
    private func followDefinitions() {
        func next(_ json: String?) -> WorkspaceExecutionEnvironment? {
            let saved = ExecutionEnvironmentStore.decode(json)
            guard let current = current(saved), current.definitionID != saved.definitionID else { return nil }
            return current.keepingChoices(of: saved)
        }
        if let workspace, let environment = next(workspace.activeExecutionEnvironmentJSON) {
            workspace.activeExecutionEnvironmentJSON = ExecutionEnvironmentStore.encode(environment)
            workspace.updatedAt = Date()
            audit("definition_changed", environment)
        }
        if let selectedTask, !isPinned, let environment = next(selectedTask.executionEnvironmentSnapshotJSON) {
            selectedTask.executionEnvironmentSnapshotJSON = ExecutionEnvironmentStore.encodeSnapshot(environment)
            selectedTask.updatedAt = Date()
            audit("definition_changed", environment)
        }
    }

    /// The containers a person can choose, in the project's order.
    private var containers: [(environment: WorkspaceExecutionEnvironment, title: String)] {
        // The workspace's own, or the one it used before it went back to Host.
        let remembered = ExecutionEnvironmentStore.container(in: workspace?.activeExecutionEnvironmentJSON)
        let found = definitions.map { definition -> WorkspaceExecutionEnvironment in
            let known = [selectedEnvironment, remembered].compactMap { $0 }
                .filter { $0.definitionSource == definition.definitionSource }
            let earlier = known.first { $0.definitionID == definition.definitionID } ?? known.first
            return earlier.map(definition.keepingChoices) ?? definition
        }
        // Not what the files define: a named image, or a version the files no
        // longer have. An earlier version only while it is the one in use.
        var others: [(environment: WorkspaceExecutionEnvironment, isEarlier: Bool)] = []
        for (candidate, inUse) in [(selectedEnvironment, true), (remembered, false)] {
            guard let candidate, candidate.isContainerized,
                  !(found + others.map(\.environment)).contains(where: { $0.id == candidate.id }) else { continue }
            let isEarlier = current(candidate) != nil
            if isEarlier, !inUse { continue }
            others.append((candidate, isEarlier))
        }
        let definitionsAreOne = found.count <= 1
        let isOnly = found.count + others.count <= 1
        return found.map { (environment: $0, title: definitionsAreOne ? "Container" : $0.displayName) }
            + others.map { other in
                let title = other.isEarlier
                    ? (definitionsAreOne ? "Container" : other.environment.displayName) + " (earlier version)"
                    : (isOnly ? "Container" : other.environment.displayName)
                return (environment: other.environment, title: title)
            }
    }

    // MARK: - Choices

    func select(_ optionID: String) {
        if optionID == WorkspaceContainerPresentation.Option.hostID {
            guard !selectedEnvironment.isHost else { return }
            let unwanted = request
            save(.host)
            stopUnwanted(unwanted)
        } else if let container = containers.first(where: { $0.environment.id == optionID })?.environment {
            guard container.id != selectedEnvironment.id else { return }
            let unwanted = request
            save(container)
            stopUnwanted(unwanted)
            prepare(retrying: true, asked: true)
        }
    }

    /// The stage of the Dockerfile to build, instead of the definition's own.
    func selectBuildStage(_ stage: String) {
        guard selectedEnvironment.isContainerized, let definition = current(selectedEnvironment) else { return }
        // The last stage without a name is what the definition builds itself.
        let chosen = stage == Self.finalStage
            ? (definition.buildTarget == nil ? definition : nil)
            : definition.choosing(stage: stage)
        guard let chosen, chosen.id != selectedEnvironment.id else { return }
        let unwanted = request
        save(chosen.keepingCredentials(of: selectedEnvironment))
        stopUnwanted(unwanted)
        prepare(retrying: true, asked: true)
    }

    /// A task moved to another place is the same task, so what the person
    /// declined for it stays declined, unless this is that choice changing.
    private func save(_ environment: WorkspaceExecutionEnvironment, keepingDeclines: Bool = true) {
        var environment = environment
        if let selectedTask {
            if keepingDeclines { environment.keepDeclines(of: DockerExecutionPlanner.resolveEnvironment(for: selectedTask), for: selectedTask.id) }
            selectedTask.executionEnvironmentSnapshotJSON = ExecutionEnvironmentStore.encodeSnapshot(environment)
            selectedTask.updatedAt = Date()
        } else if let workspace {
            workspace.activeExecutionEnvironmentJSON = environment.isHost
                ? ExecutionEnvironmentStore.encodeHost(
                    remembering: ExecutionEnvironmentStore.container(in: workspace.activeExecutionEnvironmentJSON)
                )
                : ExecutionEnvironmentStore.encode(environment)
            workspace.updatedAt = Date()
        }
        audit(isPinned ? "pinned_task_environment_updated" : "changed", environment)
        syncSelectedEnvironment()
    }

    /// Work for a container nobody has chosen any more. The workspace can still
    /// want what a draft gave up.
    private func stopUnwanted(_ earlier: WorkspaceContainerPreparer.Request?) {
        guard let earlier, earlier.key != request?.key,
              ExecutionEnvironmentStore.decode(workspace?.activeExecutionEnvironmentJSON).id != earlier.environment.id else { return }
        preparer.stop(earlier.key)
    }

    private func audit(_ result: String, _ environment: WorkspaceExecutionEnvironment) {
        AppLogger.audit(.executionEnvironmentChanged, category: "ExecutionEnvironment", fields: [
            "result": result, "environment": environment.kind.rawValue, "environment_id": environment.id,
            "scope": selectedTask == nil ? "workspace" : (isPinned ? "pinned_task" : "draft"),
            "task_id": selectedTask?.id.uuidString ?? ""
        ])
    }

    // MARK: - Problems

    /// The row may show something else by the time the fix ends. Only the
    /// container that had the problem is asked for again.
    func fix(_ fix: WorkspaceContainerPresentation.Fix) async {
        let asked = request?.key
        switch fix {
        case .startDocker:
            await preparer.startDocker()
        case .signInToGoogleCloud:
            await signInToGoogleCloud()
            return
        case .retry:
            await refresh()
        }
        guard asked == request?.key else { return }
        // The person asked for it, so a task that already ran gets its
        // container ready too, and not only looked at.
        prepare(retrying: true, asked: true)
    }

    private func signInToGoogleCloud() async {
        if case .waiting = signIn { return }
        signIn = .waiting(command: nil)
        present()
        switch await googleCloud.run(needsCommand: { [weak self] in
            self?.signIn = .waiting(command: $0)
            self?.present()
        }) {
        case .signedIn: signIn = .idle
        case .notInstalled: signIn = .ended("The gcloud command was not found on this Mac. Install the Google Cloud CLI, then try again.")
        case .needsCommand(let command): signIn = .ended("Run this in Terminal, then try again:\n\(command)")
        case .timedOut: signIn = .ended("The sign-in in Terminal did not finish. Try again.")
        }
        syncSelectedEnvironment()
    }

    // MARK: - Credentials

    private static let googleCloudID = ExecutionEnvironmentCredentialProjection.gcpADCID

    /// Asked of the same checkout, with the same answers, as the next launch.
    private func readCredentials(of environment: WorkspaceExecutionEnvironment, workspace: Workspace) {
        let task: AgentTask
        if let selectedTask { task = selectedTask } else {
            task = AgentTask(title: "Credential readiness", goal: "Evaluate Docker credentials", workspace: workspace)
            task.executionEnvironmentSnapshotJSON = ExecutionEnvironmentStore.encode(environment)
        }
        let report = ExecutionEnvironmentCredentialReadinessService.evaluate(
            task: task, codeDirectory: environment.sourcePath ?? workspace.activeWorkingPath ?? workspace.primaryPath,
            homeDirectoryPath: googleCloud.homeDirectory
        )
        credentials = report
        let isConnected = environment.effectiveCredentialProjections.contains { $0.id == Self.googleCloudID }
        guard isConnected || (hasGoogleCloudFile && report.shouldBlockLaunch) else {
            googleCloudUse = hasGoogleCloudFile ? .notConnected : nil
            return
        }
        let checkout = TaskWorkspaceAccess(task: task).codeWorkingDirectory
        guard let modelContext = workspace.modelContext, ContainerCredentialTrustService.isTrusted(
            .resolve(environment: environment, checkout: checkout), modelContext: modelContext
        ) else {
            googleCloudUse = .asksFirst
            return
        }
        googleCloudUse = .connected
        leavesOutCommands = environment.setupCommands?.isEmpty == false
            && !ContainerCredentialSubject.commandsAreTheProjects(environment, checkout: checkout)
    }

    private var googleCloudFolder: String {
        ExecutionEnvironmentCredentialProjection.defaultGCPADCHostPath(homeDirectory: googleCloud.homeDirectory)
    }

    /// Connecting takes back an earlier no. The next run still asks before a
    /// project without a yes gets the credential. Disconnecting takes the yes
    /// back too, and the container then does without: this task's, or that of
    /// every new task.
    func setGoogleCloud(connected: Bool) {
        guard selectedEnvironment.isContainerized, !connected || hasGoogleCloudFile else { return }
        var environment = selectedEnvironment
        if connected {
            environment.allowAgain(Self.googleCloudID)
            environment.setCredentialProjections(
                environment.effectiveCredentialProjections.filter { $0.id != Self.googleCloudID } + [.gcpADC(hostPath: googleCloudFolder)]
            )
        } else {
            environment.decline(Self.googleCloudID, onlyIn: selectedTask?.id)
        }
        save(environment, keepingDeclines: false)
        guard !connected, let workspace, let modelContext = workspace.modelContext else { return }
        ContainerCredentialTrustService.forget(
            folders: [environment.sourcePath, workspace.activeWorkingPath, workspace.primaryPath].compactMap { $0 } + workspace.additionalPaths,
            task: selectedTask, modelContext: modelContext
        )
    }

    // MARK: - Rows

    private func titleOfSelection(in containers: [(environment: WorkspaceExecutionEnvironment, title: String)]) -> String {
        guard selectedEnvironment.isContainerized else { return "Host" }
        return containers.first { $0.environment.id == selectedEnvironment.id }?.title ?? "Container"
    }

    private func present() {
        let containers = containers
        let title = titleOfSelection(in: containers)
        if title != selectedTitle { selectedTitle = title }
        let next = rows(containers)
        if next != presentation { presentation = next }
    }

    private func rows(_ containers: [(environment: WorkspaceExecutionEnvironment, title: String)]) -> WorkspaceContainerPresentation? {
        guard !containers.isEmpty || !candidates.isEmpty else { return nil }
        let isContainer = selectedEnvironment.isContainerized
        let state = isContainer ? preparation : nil
        let title = selectedTask == nil ? "Run new tasks in" : (isPinned ? "Pinned to" : "Run this draft in")
        let options = [WorkspaceContainerPresentation.Option(
            id: WorkspaceContainerPresentation.Option.hostID, title: "Host", isSelected: !isContainer
        )] + containers.map {
            .init(id: $0.environment.id, title: $0.title, isSelected: isContainer && $0.environment.id == selectedEnvironment.id)
        }
        let problem = isContainer ? problem(state) : nil
        return WorkspaceContainerPresentation(
            title: title,
            value: value(state, problem: problem),
            isContainer: isContainer,
            isWorking: state?.isWorking == true,
            help: help(state),
            options: containers.isEmpty ? [] : options,
            details: details(of: isContainer ? selectedEnvironment : containers.first?.environment),
            problem: problem
        )
    }

    /// What the row says on its right, short enough for the rail: while the
    /// container is being made only how far it is, since the icon already says
    /// that it is a container.
    private func value(_ state: WorkspaceContainerPreparer.State?, problem: WorkspaceContainerPresentation.Problem?) -> String {
        guard problem == nil, let suffix = WorkspaceContainerPresentation.suffix(state) else { return selectedTitle }
        return state?.isWorking == true ? suffix : "\(selectedTitle) · \(suffix)"
    }

    private func help(_ state: WorkspaceContainerPreparer.State?) -> String {
        let place = selectedEnvironment.isHost
            ? "Project commands run on this Mac." : "Project commands run in the project's container. The AI provider stays on this Mac."
        guard selectedTask != nil else { return place + " Tasks that already exist keep the place they have." }
        return isPinned ? place + " A change applies to this task's next retry." : place + " A change applies to this draft only."
    }

    private func problem(_ state: WorkspaceContainerPreparer.State?) -> WorkspaceContainerPresentation.Problem? {
        if let refusal { return .init(title: "This container cannot run", fix: .retry, detail: refusal) }
        if let problem = WorkspaceContainerPresentation.problem(
            state, dockerStart: preparer.dockerStart, builds: DockerImageBuildRequest(environment: selectedEnvironment) != nil
        ) { return problem }
        guard let credentials, credentials.shouldBlockLaunch, !hasGoogleCloudFile else { return nil }
        let reason = "This project uses BigQuery or dbt, and this Mac has no Google Cloud sign-in to share with its container."
        switch signIn {
        case .idle: return .init(title: "Google Cloud", fix: .signInToGoogleCloud, detail: reason)
        case .waiting(let command):
            return .init(title: "Waiting for the sign-in…", fix: .signInToGoogleCloud, isFixing: true,
                         detail: command.map { "Run this in Terminal:\n\($0)" } ?? "Finish the sign-in that opened in Terminal.")
        case .ended(let detail): return .init(title: "Google Cloud", fix: .signInToGoogleCloud, detail: detail)
        }
    }

    private func details(of environment: WorkspaceExecutionEnvironment?) -> [WorkspaceContainerPresentation.Detail] {
        typealias Detail = WorkspaceContainerPresentation.Detail
        var details: [Detail] = []
        if let environment {
            if let file = environment.definitionFile {
                details.append(Detail(key: "Source", value: file, help: environment.definitionSource))
            }
            if let image = environment.image { details.append(Detail(key: "Image", value: image, help: image)) }
            // An unnamed last stage is a choice only while the definition
            // itself names no target: building it means building without one.
            let definition = current(environment)
            let stages = (stages[definition?.id ?? ""] ?? [])
                .filter { !$0.isEmpty || definition?.buildTarget == nil }
                .map { $0.isEmpty ? Self.finalStage : $0 }
            if stages.count > 1, environment.dockerfilePath != nil {
                details.append(Detail(
                    key: "Build stage", value: environment.buildTarget ?? stages[stages.count - 1],
                    choices: environment.id == selectedEnvironment.id ? stages : []
                ))
            }
            let checkout = request?.specification.checkoutPath ?? environment.sourcePath ?? workspace?.primaryPath ?? ""
            let path = request?.environment.id == environment.id ? request?.specification.configuration.workdir : nil
            details.append(Detail(
                key: "Project folder", value: environment.awaitsImagePath ? "Known after the build" : path ?? environment.containerWorkingDirectory,
                help: "\(checkout) on this Mac"
            ))
            if let volumes = environment.namedVolumes, !volumes.isEmpty {
                details.append(Detail(
                    key: "Volumes", value: volumes.map(\.name).joined(separator: ", "),
                    help: volumes.map { "\($0.name): \($0.containerPath)" }.joined(separator: "\n")
                ))
            }
            if let services = environment.companionServices, !services.isEmpty {
                details.append(Detail(
                    key: "Services", value: services.map(\.name).joined(separator: ", "),
                    help: "They start beside each task's container and stop with it."
                ))
            }
            let isInUse = environment.id == selectedEnvironment.id
            if isInUse, let googleCloudDetail { details.append(googleCloudDetail) }
            for item in environment.leftOutItems ?? [] { details.append(Detail(key: "Left out", value: item.item, note: item.reason)) }
            if isInUse, leavesOutCommands {
                details.append(Detail(
                    key: "Left out", value: "Setup and start commands",
                    note: "They do not run in this container while Google Cloud is connected. Each task says so, and its agent can run them."
                ))
            }
        }
        for candidate in candidates where candidate.environment.image == nil {
            let file = candidate.environment.definitionFile
                ?? candidate.environment.composeFilePath.map { ($0 as NSString).lastPathComponent } ?? candidate.environment.displayName
            details.append(Detail(key: "Not used", value: file, note: candidate.issue))
        }
        return details
    }

    private var googleCloudDetail: WorkspaceContainerPresentation.Detail? {
        switch googleCloudUse {
        case .connected?:
            return .init(key: "Google Cloud", value: "Connected",
                         help: "The container reads this Mac's Google Cloud sign-in. It cannot change it.", verb: .disconnectGoogleCloud)
        case .asksFirst?:
            let isConnected = selectedEnvironment.effectiveCredentialProjections.contains { $0.id == Self.googleCloudID }
            return .init(key: "Google Cloud", value: "Asks first",
                         help: "Before a container of this project gets this Mac's Google Cloud sign-in, the task asks you, once per project.",
                         verb: isConnected ? .disconnectGoogleCloud : nil)
        case .notConnected?:
            return .init(key: "Google Cloud", value: "Not connected",
                         help: "The container works without this Mac's Google Cloud sign-in.", verb: .connectGoogleCloud)
        case nil:
            return nil
        }
    }

    // MARK: - An image a person names

    func openImageComposer(for workspace: Workspace) { imageComposerWorkspaceID = workspace.id }

    func showsImageComposer(for workspace: Workspace) -> Bool {
        imageComposerWorkspaceID == workspace.id || imageRequests[workspace.id]?.isPreparing == true
    }

    /// Starts `useImage` for the composer, which follows `imageRequests` and
    /// can be closed and opened again meanwhile.
    func requestImage(named reference: String, for workspace: Workspace) {
        let id = workspace.id
        let image = reference.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !image.isEmpty, self.workspace === workspace, imageRequests[id]?.isPreparing != true else { return }
        imageRequests[id] = .preparing(image)
        imageRequestTasks[id] = Task {
            let reason = await useImage(named: image)
            // Cancelled: the composer is closed, or shows a newer request.
            guard !Task.isCancelled else { return }
            imageRequestTasks[id] = nil
            imageRequests[id] = reason.map { .failed(image: image, reason: $0) }
            if reason == nil, imageComposerWorkspaceID == id { imageComposerWorkspaceID = nil }
        }
    }

    /// Only the person stops a download; hiding the composer does not.
    func cancelImageRequest(for workspace: Workspace) {
        imageRequestTasks.removeValue(forKey: workspace.id)?.cancel()
        imageRequests[workspace.id] = nil
        if imageComposerWorkspaceID == workspace.id { imageComposerWorkspaceID = nil }
    }

    /// `Run in a container…`: makes the image a person named this workspace's
    /// environment. Returns the reason when it could not, for the row that asked.
    ///
    /// The workspace default always changes, because that is what the Environment
    /// box describes for new work. A draft task follows it; a task that already
    /// ran keeps the environment it is pinned to.
    func useImage(named reference: String) async -> String? {
        guard let workspace else { return "Open a workspace first." }
        guard !isPreparingImage else { return "ASTRA is still getting another image ready. Try again when it finishes." }
        isPreparingImage = true
        defer { isPreparingImage = false }
        // The task on screen can change during a long download. Only the one
        // the person was looking at when they asked follows the new image.
        let askedTask = selectedTask
        let askedTaskWasStored = askedTask?.modelContext != nil
        let requested = reference.trimmingCharacters(in: .whitespacesAndNewlines)
        AppLogger.audit(.executionEnvironmentChanged, category: "ExecutionEnvironment", fields: [
            "result": "named_image_prepare_started",
            "image": requested
        ], level: .info)

        switch await imagePreparer.prepareImage(requested) {
        case .failure(let error):
            let detail = error.localizedDescription
            AppLogger.audit(.executionEnvironmentChanged, category: "ExecutionEnvironment", fields: [
                "result": "named_image_prepare_failed",
                "image": requested,
                "detail": detail
            ], level: .error)
            return detail
        case .success(let summary):
            // The person may have cancelled, or closed or swapped the workspace,
            // during a long download. The image stays; nothing else changes.
            guard !Task.isCancelled, self.workspace === workspace else { return nil }
            let environment = WorkspaceExecutionEnvironment(
                id: "image:\(summary.image)",
                kind: .dockerImage,
                displayName: summary.image,
                sourcePath: workspace.primaryPath,
                image: summary.image,
                imageDigest: summary.imageID
            )
            let json = ExecutionEnvironmentStore.encode(environment)
            if workspace.activeExecutionEnvironmentJSON != json {
                workspace.activeExecutionEnvironmentJSON = json
                workspace.updatedAt = Date()
            }
            AppLogger.audit(.executionEnvironmentChanged, category: "ExecutionEnvironment", fields: [
                "result": "named_image_selected",
                "environment": environment.kind.rawValue,
                "environment_id": environment.id,
                "downloaded": summary.downloaded ? "true" : "false"
            ])
            if let askedTask, !askedTask.isDeleted, (askedTask.modelContext != nil) == askedTaskWasStored,
               askedTask.status == .draft {
                var kept = environment
                kept.keepDeclines(of: DockerExecutionPlanner.resolveEnvironment(for: askedTask), for: askedTask.id)
                askedTask.executionEnvironmentSnapshotJSON = ExecutionEnvironmentStore.encodeSnapshot(kept)
                askedTask.updatedAt = Date()
            }
            syncSelectedEnvironment()
            await refresh()
            return nil
        }
    }
}
