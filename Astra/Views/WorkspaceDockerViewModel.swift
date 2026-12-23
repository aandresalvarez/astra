import Foundation
import SwiftUI
import ASTRACore
import ASTRAModels

struct DockerEnvironmentOption: Identifiable, Equatable, Sendable {
    var id: String
    var title: String
    var subtitle: String
    var iconSystemName: String
    var help: String
    var isSelected: Bool
    var isEnabled: Bool
    var environment: WorkspaceExecutionEnvironment
}

struct DockerRuntimeContractRow: Identifiable, Equatable, Sendable {
    var id: String
    var title: String
    var subtitle: String
    var iconSystemName: String
    var help: String
}

@MainActor
final class WorkspaceDockerViewModel: ObservableObject {
    @Published var candidates: [DockerWorkspaceCandidate] = []
    @Published var selectedEnvironment: WorkspaceExecutionEnvironment = .host
    @Published var isRefreshing = false
    @Published var isBuildingImage = false
    @Published private(set) var isPreparingImage = false
    /// What the image composer shows, by workspace. It lives here because the
    /// composer goes away when its box is collapsed and the download does not.
    @Published private(set) var imageRequests: [UUID: ImageRequest] = [:]
    @Published private(set) var imageComposerWorkspaceID: UUID?
    @Published private(set) var imageInventoryError: DockerImageInventoryError?
    @Published var errorMessage: String?
    @Published var statusMessage: String?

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

    private var imageRequestTasks: [UUID: Task<Void, Never>] = [:]
    private var workspace: Workspace?
    private var selectedTask: AgentTask?
    private let imageInventory: any DockerImageInventoryListing
    private let imageReadiness: any DockerImageReadinessChecking
    private let imageBuilder: any DockerImageBuilding
    private let imagePreparer: any DockerImagePreparing
    private let workspacePathResolver: any DockerImageWorkspacePathResolving
    /// The definitions the project's files hold now, among `candidates`.
    private var definedIDs: Set<String> = []
    /// Definitions whose build or download did not give a usable image, the one
    /// tried longest ago first.
    private var failedSetupIDs: [String] = []
    private let fileManager: FileManager
    private let homeDirectoryPath: String
    private let composeReader: any ComposeProjectReading

    init(
        imageBuilder: any DockerImageBuilding = DockerImageBuildService(),
        fileManager: FileManager = .default,
        homeDirectoryPath: String = FileManager.default.homeDirectoryForCurrentUser.path
    ) {
        self.imageInventory = DockerImageInventoryService()
        self.imageReadiness = DockerImageReadinessService()
        self.imageBuilder = imageBuilder
        self.imagePreparer = DockerImagePreparationService()
        self.workspacePathResolver = DockerImageWorkspacePathService()
        self.composeReader = ComposeProjectReader()
        self.fileManager = fileManager
        self.homeDirectoryPath = WorkspacePathPresentation.standardizedPath(homeDirectoryPath)
    }

    /// Dependency-injection initializer. Tests that supply a synthetic image
    /// inventory may omit a readiness checker because those fixtures already
    /// define their listed images as authoritative; production always uses the
    /// launch-equivalent `DockerImageReadinessService` above.
    init(
        imageInventory: any DockerImageInventoryListing,
        imageReadiness: any DockerImageReadinessChecking = ListedImageReadinessChecker(),
        imageBuilder: any DockerImageBuilding = DockerImageBuildService(),
        imagePreparer: any DockerImagePreparing = DockerImagePreparationService(),
        workspacePathResolver: any DockerImageWorkspacePathResolving = FixedWorkspacePathResolver(),
        composeReader: any ComposeProjectReading = MissingComposeReader(),
        fileManager: FileManager = .default,
        homeDirectoryPath: String = FileManager.default.homeDirectoryForCurrentUser.path
    ) {
        self.imageInventory = imageInventory
        self.imageReadiness = imageReadiness
        self.imageBuilder = imageBuilder
        self.imagePreparer = imagePreparer
        self.workspacePathResolver = workspacePathResolver
        self.composeReader = composeReader
        self.fileManager = fileManager
        self.homeDirectoryPath = WorkspacePathPresentation.standardizedPath(homeDirectoryPath)
    }

    func setup(for workspace: Workspace, selectedTask: AgentTask? = nil, refreshInventory: Bool = true) {
        self.workspace = workspace
        self.selectedTask = selectedTask
        syncSelectedEnvironment()
        if refreshInventory { Task { await refresh() } }
    }

    #if DEBUG
    func setWorkspaceForTesting(_ workspace: Workspace, selectedTask: AgentTask? = nil) {
        self.workspace = workspace
        self.selectedTask = selectedTask
        syncSelectedEnvironment()
    }
    #endif

    func refresh() async {
        guard let workspace else { return }
        isRefreshing = true
        statusMessage = nil
        defer { isRefreshing = false }

        let discovered = await Self.discover(
            primaryPath: workspace.primaryPath, additionalPaths: workspace.additionalPaths, compose: composeReader
        )
        let loadedImages = await imageInventory.listLoadedImages()
        guard self.workspace === workspace else { return }
        var next = discovered
        switch loadedImages {
        case .success(let images):
            imageInventoryError = nil
            next = await Self.preparedDefinitions(
                discovered, images: images, readiness: imageReadiness, workspacePathResolver: workspacePathResolver
            )
            let discoveredImages = imageCandidates(for: workspace, images: images)
                + namedImageCandidates()
            for candidate in await Self.validateImageCandidates(discoveredImages, readiness: imageReadiness) {
                // A saved definition keeps its saved path, whatever the image says.
                next.append(candidate.environment.isProjectDefinition
                    ? await Self.checkingShell(candidate, workspacePathResolver, takesImageFolder: false)
                    : candidate)
            }
        case .failure(let error):
            imageInventoryError = error
        }

        definedIDs = Self.definitionIDs(discovered)
        candidates = Self.deduplicated(next)
        syncSelectedEnvironment()
    }

    var shouldShowSection: Bool {
        selectedEnvironment.isContainerized || !candidates.isEmpty
    }

    var runnableCandidates: [DockerWorkspaceCandidate] {
        candidates.filter(\.isRunnable)
    }

    /// The project definition the setup row acts on: the first one without an
    /// image on this Mac, else the first one that can be built again. One that
    /// failed, or whose image cannot be used, goes behind the others, so each
    /// gets its turn and none hides the rest.
    ///
    /// Never a saved copy whose files changed: building it would put the new
    /// files under the old definition's tag, which pinned tasks still use.
    var setupCandidate: DockerWorkspaceCandidate? {
        let definitions = candidates.filter { definedIDs.contains($0.id) && $0.environment.image != nil }
        return definitions.first { !$0.isRunnable && !$0.didFailImageCheck && !failedSetupIDs.contains($0.id) }
            ?? definitions.filter { !$0.isRunnable }.min { lastFailure($0) < lastFailure($1) }
            ?? definitions.first { DockerImageBuildRequest(environment: $0.environment) != nil }
    }

    private func lastFailure(_ candidate: DockerWorkspaceCandidate) -> Int {
        failedSetupIDs.firstIndex(of: candidate.id) ?? -1
    }

    private func noteFailedSetup(_ id: String?) {
        guard let id else { return }
        failedSetupIDs.removeAll { $0 == id }
        failedSetupIDs.append(id)
    }

    var environmentOptions: [DockerEnvironmentOption] {
        var options = [
            environmentOption(for: .host, isEnabled: canSelectEnvironmentOption)
        ]
        options.append(contentsOf: runnableCandidates.map {
            environmentOption(for: $0.environment, isEnabled: canSelectEnvironmentOption)
        })

        if selectedEnvironment.isContainerized,
           !options.contains(where: { $0.environment.id == selectedEnvironment.id }) {
            options.insert(environmentOption(
                for: selectedEnvironment,
                isEnabled: false,
                subtitleOverride: "\(selectedSubtitle) unavailable in Docker inventory"
            ), at: min(1, options.count))
        }
        return options
    }

    var canChangeActiveEnvironment: Bool {
        guard let task = selectedTask else { return true }
        return task.status == .draft
    }

    var canUseEnvironmentPicker: Bool {
        canChangeActiveEnvironment || canRepinPinnedTaskEnvironment
    }

    var canRepinPinnedTaskEnvironment: Bool {
        guard let task = selectedTask,
              task.status != .draft || !task.runs.isEmpty else {
            return false
        }
        return pinnedTaskEnvironmentTargets.contains {
            $0.signatureFingerprint != selectedEnvironment.signatureFingerprint
        }
    }

    private var canSelectEnvironmentOption: Bool {
        canChangeActiveEnvironment || canRepinPinnedTaskEnvironment
    }

    var canRepairCredentialProjection: Bool {
        guard let task = selectedTask,
              !canChangeActiveEnvironment,
              !task.runs.isEmpty else {
            return false
        }
        return task.runs.allSatisfy(Self.isCredentialProjectionSetupFailure)
    }

    var canUpdatePinnedTaskCredentialProjection: Bool {
        guard selectedTask != nil,
              !canChangeActiveEnvironment,
              selectedEnvironment.isContainerized,
              gcpADCCredentialFileExists,
              let report = credentialReadinessReport,
              report.shouldBlockLaunch,
              report.requiredProjectionIDs.contains(ExecutionEnvironmentCredentialProjection.gcpADCID) else {
            return false
        }
        switch report.state {
        case .hostCredentialAvailableButNotProjected,
             .pinnedTaskSnapshotMissingProjection,
             .projectedButHostCredentialMissing:
            return true
        case .notRequired,
             .requiredButHostCredentialMissing,
             .ready,
             .failed:
            return false
        }
    }

    var canSwitchPinnedTaskToWorkspaceEnvironment: Bool {
        guard let task = selectedTask,
              !canChangeActiveEnvironment,
              task.status != .draft,
              let workspaceEnvironment = workspaceDefaultEnvironment,
              workspaceEnvironment.isContainerized else {
            return false
        }
        return selectedEnvironment.signatureFingerprint != keepingTaskDeclines(in: workspaceEnvironment).signatureFingerprint
    }

    /// An environment to put in place of the selected task's own, with the
    /// credentials the person declined for that task still declined.
    private func keepingTaskDeclines(in environment: WorkspaceExecutionEnvironment) -> WorkspaceExecutionEnvironment {
        guard let selectedTask else { return environment }
        return Self.keepingDeclines(of: selectedTask, in: environment)
    }

    private static func keepingDeclines(of task: AgentTask, in environment: WorkspaceExecutionEnvironment) -> WorkspaceExecutionEnvironment {
        var kept = environment
        kept.keepDeclines(of: ExecutionEnvironmentStore.decode(task.executionEnvironmentSnapshotJSON), for: task.id)
        return kept
    }

    var pinnedTaskEnvironmentActionTitle: String {
        guard let environment = workspaceDefaultEnvironment else {
            return "Use workspace container"
        }
        return "Retry in \(environment.displayName)"
    }

    var pinnedTaskEnvironmentActionSubtitle: String {
        guard let environment = workspaceDefaultEnvironment else {
            return "Switch the next retry to the workspace default container."
        }
        if let image = environment.image {
            return "Next retry will run project commands in \(image)."
        }
        return "Next retry will use the workspace default container."
    }

    var pinnedTaskEnvironmentActionHelp: String {
        guard let environment = workspaceDefaultEnvironment else {
            return pinnedTaskEnvironmentActionSubtitle
        }
        let effect = selectedEnvironmentEffect(for: environment)
        return "This changes only this task's next run snapshot. Earlier run manifests stay unchanged. \(effect)"
    }

    var activeScopeLabel: String {
        guard let task = selectedTask else { return "Workspace default" }
        return task.status == .draft ? "Draft task" : "Pinned task"
    }

    var selectedTitle: String {
        selectedEnvironment.isHost ? "Host" : selectedEnvironment.displayName
    }

    var selectedSubtitle: String {
        if selectedEnvironment.isHost {
            return "Runs directly on macOS"
        }
        if let image = selectedEnvironment.image {
            if selectedEnvironment.workspaceCommandsRunInsideContainer {
                return "Commands run in image \(image)"
            }
            return "Provider runs in image \(image)"
        }
        return selectedEnvironment.kind.rawValue
    }

    var environmentPickerTitle: String {
        guard let task = selectedTask else { return "Run new tasks in" }
        return task.status == .draft ? "Run this draft in" : "Pinned to"
    }

    var environmentPickerSubtitle: String {
        if selectedEnvironment.isHost {
            return "Host - providers run directly on macOS"
        }
        if let image = selectedEnvironment.image {
            if selectedEnvironment.workspaceCommandsRunInsideContainer {
                return "\(selectedEnvironment.displayName) - commands in \(image)"
            }
            return "\(selectedEnvironment.displayName) - provider in \(image)"
        }
        return "\(selectedEnvironment.displayName) - \(selectedEnvironment.kind.rawValue)"
    }

    var environmentPickerHelp: String {
        if canRepinPinnedTaskEnvironment {
            let effect = selectedEnvironmentEffect(for: selectedEnvironment)
            return "Pinned task. Changing this updates only this task's next retry snapshot. Earlier run manifests keep their recorded environment. \(effect)"
        }
        if !canChangeActiveEnvironment {
            return "Pinned task. This task keeps \(selectedTitle) because it already has execution history, and no alternate loaded Docker image is available yet. Build or load an image, then select it here for the next retry."
        }

        let scope = selectedTask == nil
            ? "Changing this sets the workspace default for new tasks. Existing tasks and runs keep their pinned environment."
            : "Changing this sets only this draft task. The workspace default is unchanged."
        let effect = selectedEnvironmentEffect(for: selectedEnvironment)
        return "\(scope) \(effect)"
    }

    var runtimeContractRows: [DockerRuntimeContractRow] {
        if selectedEnvironment.isHost {
            return [
                DockerRuntimeContractRow(
                    id: "provider",
                    title: "Provider: Host",
                    subtitle: "AI provider CLI runs on macOS.",
                    iconSystemName: "cpu",
                    help: "ASTRA launches the selected AI provider directly on this Mac."
                ),
                DockerRuntimeContractRow(
                    id: "workspace-commands",
                    title: "Workspace commands: Host",
                    subtitle: "Project shell commands run on macOS.",
                    iconSystemName: "terminal",
                    help: "Provider shell tools execute against the host workspace and ASTRA's macOS sandbox grants."
                )
            ]
        }

        let image = selectedEnvironment.image ?? selectedEnvironment.displayName
        var rows = [
            DockerRuntimeContractRow(
                id: "provider",
                title: "Provider: Host",
                subtitle: "AI provider stays on macOS.",
                iconSystemName: "cpu",
                help: "ASTRA keeps provider CLIs on the host so provider authentication, browser bridges, and control-plane capabilities are managed by ASTRA instead of being baked into the image."
            ),
            DockerRuntimeContractRow(
                id: "workspace-commands",
                title: "Workspace commands: Docker image",
                subtitle: "Project shell runs in \(image).",
                iconSystemName: "shippingbox.fill",
                help: "workspace_shell and workspace_job_start execute inside the selected Docker image, with the workspace mounted at \(selectedEnvironment.containerWorkingDirectory)."
            ),
            DockerRuntimeContractRow(
                id: "host-capabilities",
                title: "Host capabilities: ASTRA managed",
                subtitle: "GitHub, Jira, GCloud, SSH, browser, and Keychain stay outside workspace_shell.",
                iconSystemName: "link.circle",
                help: "Control-plane work must use enabled ASTRA capabilities. The Docker workspace shell is only for project commands inside the image."
            )
        ]
        if shouldShowCredentialProjectionRow {
            rows.append(DockerRuntimeContractRow(
                id: "gcp-credentials",
                title: credentialProjectionTitle,
                subtitle: credentialProjectionSubtitle,
                iconSystemName: "key.fill",
                help: credentialProjectionHelp
            ))
        }
        return rows
    }

    var dockerIssueTitle: String? {
        if unavailableImageCandidate != nil {
            return "Docker image is not runnable"
        }
        switch imageInventoryError {
        case .cliMissing:
            return "Docker CLI was not found"
        case .unavailable:
            return "Docker is not connected"
        case .unsafeRemoteContext:
            return "Docker context needs approval"
        case nil:
            return nil
        }
    }

    var dockerIssueSubtitle: String? {
        if let candidate = unavailableImageCandidate {
            return candidate.issue ?? "Docker cannot resolve the selected image reference."
        }
        switch imageInventoryError {
        case .cliMissing:
            return "Install or reopen Docker Desktop, then refresh."
        case .unavailable:
            return "Start Docker Desktop, then refresh."
        case .unsafeRemoteContext:
            return "Switch to a local Docker context and unset DOCKER_HOST, then refresh."
        case nil:
            return nil
        }
    }

    var imageInventoryIssue: String? {
        unavailableImageCandidate?.issue ?? imageInventoryError?.localizedDescription
    }

    private var unavailableImageCandidate: DockerWorkspaceCandidate? {
        let unavailable = candidates.filter {
            !$0.isRunnable && ($0.environment.kind == .dockerImage || $0.didFailImageCheck)
        }
        if let selected = unavailable.first(where: { isSelected($0) }) { return selected }
        return runnableCandidates.isEmpty ? unavailable.first : nil
    }

    var buildCommand: String? {
        // The dev container build tool builds an image with features in it.
        guard let request = buildRequest, request.features == nil else { return nil }
        // The image name is already safe and stays readable.
        return (["docker"] + request.dockerArguments.map {
            $0 == request.image || $0.hasPrefix("-") || $0 == "build" ? $0 : shellQuote($0)
        }).joined(separator: " ")
    }

    var buildRequest: DockerImageBuildRequest? {
        setupCandidate.flatMap { DockerImageBuildRequest(environment: $0.environment) }
    }

    var setupImage: String? { setupCandidate?.environment.image }
    var setupVerb: String { buildRequest == nil ? "Download" : "Build" }
    var isPreparingSetupImage: Bool { isBuildingImage || isPreparingImage }

    var setupActionTitle: String {
        if isBuildingImage { return "Building workspace image" }
        if buildRequest == nil { return isPreparingImage ? "Downloading workspace image" : "Download workspace image" }
        return runnableCandidates.isEmpty ? "Build workspace image" : "Build another image"
    }

    var setupActionSubtitle: String {
        guard let request = buildRequest else {
            if let setupImage {
                let source = setupCandidate?.environment.kind == .dockerCompose ? "Compose file" : "dev container"
                return "Download \(setupImage), the image this project's \(source) names."
            }
            return "Load or build a Docker image that matches this workspace."
        }
        if isBuildingImage {
            return "Docker is building \(request.image)."
        }
        switch setupCandidate?.environment.kind {
        case .devcontainer: return "Build \(request.image) from this project's dev container."
        case .dockerCompose: return "Build \(request.image) from this project's Compose file."
        default: return "Build \(request.image) from this workspace Dockerfile."
        }
    }

    var setupActionHelp: String {
        let action = buildCommand ?? setupActionSubtitle
        guard let candidate = setupCandidate, candidate.didFailImageCheck, let issue = candidate.issue else { return action }
        return "\(issue)\n\(action)"
    }

    var shouldShowCredentialProjectionRow: Bool {
        selectedEnvironment.isContainerized
    }

    var credentialProjectionTitle: String {
        if let report = credentialReadinessReport {
            switch report.state {
            case .ready:
                return "GCP credentials ready"
            case .requiredButHostCredentialMissing:
                return "GCP credentials missing"
            case .hostCredentialAvailableButNotProjected:
                if canUpdatePinnedTaskCredentialProjection {
                    return "Connect task GCP credentials"
                }
                return "Connect GCP credentials"
            case .pinnedTaskSnapshotMissingProjection:
                return (canRepairCredentialProjection || canUpdatePinnedTaskCredentialProjection)
                    ? "Update task credentials"
                    : "Task missing GCP credentials"
            case .projectedButHostCredentialMissing:
                return "GCP credentials need refresh"
            case .failed:
                return "GCP credentials need review"
            case .notRequired:
                break
            }
        }
        if hasGCPADCProjection {
            return "GCP credentials connected"
        }
        if gcpADCCredentialFileExists {
            return "Connect GCP credentials"
        }
        return "GCP credentials not found"
    }

    var credentialProjectionSubtitle: String {
        if let report = credentialReadinessReport, report.state != .notRequired {
            switch report.state {
            case .ready:
                return "Application Default Credentials are projected read-only for Docker commands."
            case .hostCredentialAvailableButNotProjected:
                if canRepairCredentialProjection || canUpdatePinnedTaskCredentialProjection {
                    return "BigQuery/dbt detected. Connect ADC to this task's next retry, then retry."
                }
                return "BigQuery/dbt detected. Connect local ADC before running container tasks."
            case .pinnedTaskSnapshotMissingProjection:
                if canRepairCredentialProjection || canUpdatePinnedTaskCredentialProjection {
                    return "Workspace credentials changed. Update this task's next retry, then retry."
                }
                return "Workspace credentials changed; fork or start a new task to use them."
            case .requiredButHostCredentialMissing:
                return "BigQuery/dbt detected, but no local ADC file was found on this Mac."
            case .projectedButHostCredentialMissing:
                return "The configured ADC projection points to a missing file."
            case .failed:
                return report.detail
            case .notRequired:
                break
            }
        }
        if hasGCPADCProjection {
            return "Application Default Credentials are mounted read-only for container commands."
        }
        if gcpADCCredentialFileExists {
            return "Use local Application Default Credentials in container commands."
        }
        return "No Application Default Credentials file was found on this Mac."
    }

    var credentialProjectionActionSystemName: String {
        if credentialReadinessReport?.state == .pinnedTaskSnapshotMissingProjection {
            return "exclamationmark.triangle.fill"
        }
        if !canChangeActiveEnvironment && hasGCPADCProjection {
            return "checkmark.circle.fill"
        }
        return hasGCPADCProjection ? "minus.circle.fill" : "link.circle.fill"
    }

    var credentialProjectionIsEnabled: Bool {
        if canChangeActiveEnvironment {
            return hasGCPADCProjection || gcpADCCredentialFileExists
        }
        if hasGCPADCProjection,
           credentialReadinessReport?.state != .projectedButHostCredentialMissing {
            return false
        }
        return (canRepairCredentialProjection || canUpdatePinnedTaskCredentialProjection)
            && gcpADCCredentialFileExists
    }

    var credentialProjectionHelp: String {
        if let report = credentialReadinessReport, report.shouldBlockLaunch {
            if canRepairCredentialProjection {
                return "\(report.detail) Connect local GCP Application Default Credentials to this setup-only failed task, then retry it."
            }
            if canUpdatePinnedTaskCredentialProjection {
                return "\(report.detail) Connect local GCP Application Default Credentials to this pinned task's next retry snapshot. Earlier run manifests stay unchanged."
            }
            let remediation = report.remediation.map { " \($0)" } ?? ""
            return "\(report.detail)\(remediation)"
        }
        if !canChangeActiveEnvironment {
            if canRepairCredentialProjection {
                if hasGCPADCProjection {
                    return "This task snapshot has local GCP Application Default Credentials projected. Retry the task so ASTRA can run Docker workspace commands with those credentials."
                }
                return "This task only failed during Docker credential setup. ASTRA can connect local GCP Application Default Credentials to this task snapshot so retry uses the repaired environment."
            }
            return "Pinned task. This task keeps its current Docker credential projection because it already has execution history."
        }
        if hasGCPADCProjection {
            return "Disconnect local GCP Application Default Credentials from this Docker environment. New workspace command containers will stop mounting \(gcpADCHostPath)."
        }
        if gcpADCCredentialFileExists {
            return "Connect local GCP Application Default Credentials. ASTRA will mount \(gcpADCHostPath) read-only at \(ExecutionEnvironmentCredentialProjection.gcpADCContainerPath), set CLOUDSDK_CONFIG and GOOGLE_APPLICATION_CREDENTIALS, keep the AI provider on macOS, and let only Docker workspace commands use those credentials."
        }
        return "No Application Default Credentials file was found at \(gcpADCCredentialFilePath)."
    }

    var detectedSummary: String? {
        let names = candidates.filter { candidate in
            !candidate.isRunnable && candidate.environment.image == nil
        }.map { candidate in
            switch candidate.environment.kind {
            case .dockerfile: "Dockerfile"
            case .dockerCompose: "Compose"
            case .devcontainer: "Dev Container"
            case .dockerImage: "Image"
            case .dockerContainer: "Container"
            case .host: "Host"
            }
        }
        guard !names.isEmpty else { return nil }
        return "Detected \(names.joined(separator: ", "))"
    }

    /// Why what was detected cannot be used.
    var detectedHelp: String {
        let issues = candidates
            .filter { !$0.isRunnable && $0.environment.isProjectDefinition && $0.environment.image == nil }
            .compactMap(\.issue)
        return issues.isEmpty
            ? "Only loaded Docker images can run workspace commands right now."
            : issues.joined(separator: "\n")
    }

    func isSelected(_ candidate: DockerWorkspaceCandidate) -> Bool {
        selectedEnvironment.id == candidate.environment.id
    }

    func selectHost() {
        persist(keepingTaskDeclines(in: .host))
    }

    func selectCandidate(_ candidate: DockerWorkspaceCandidate) {
        guard candidate.isRunnable else {
            errorMessage = candidate.issue ?? "This container source is discovered but not runnable yet."
            return
        }
        persist(keepingTaskDeclines(in: candidate.environment))
    }

    func selectEnvironmentOption(_ optionID: String) {
        guard let option = environmentOptions.first(where: { $0.id == optionID }) else { return }
        guard option.isEnabled else {
            errorMessage = "No alternate loaded Docker environment is available for this pinned task yet."
            return
        }
        persist(keepingTaskDeclines(in: option.environment))
    }

    func switchPinnedTaskToWorkspaceEnvironment() {
        guard canSwitchPinnedTaskToWorkspaceEnvironment,
              let selectedTask,
              let workspaceEnvironment = workspaceDefaultEnvironment.map(keepingTaskDeclines(in:)) else {
            errorMessage = "No newer workspace Docker environment is available for this pinned task."
            return
        }
        let json = ExecutionEnvironmentStore.encodeSnapshot(workspaceEnvironment)
        selectedTask.executionEnvironmentSnapshotJSON = json
        selectedTask.updatedAt = Date()
        selectedEnvironment = workspaceEnvironment
        errorMessage = nil
        statusMessage = "Next retry will use \(workspaceEnvironment.displayName)"
        AppLogger.audit(.executionEnvironmentChanged, category: "ExecutionEnvironment", fields: [
            "result": "pinned_task_environment_updated",
            "environment": workspaceEnvironment.kind.rawValue,
            "environment_id": workspaceEnvironment.id,
            "scope": activeScopeLabel,
            "task_id": selectedTask.id.uuidString
        ])
    }

    func toggleGCPADCProjection() {
        guard selectedEnvironment.isContainerized else { return }
        let canPatchPinnedTask = canRepairCredentialProjection || canUpdatePinnedTaskCredentialProjection
        guard canChangeActiveEnvironment || canPatchPinnedTask else {
            errorMessage = "This task already has execution history, and no required Docker credential update is available for its next retry."
            return
        }

        var environment = selectedEnvironment
        var projections = environment.effectiveCredentialProjections
        if hasGCPADCProjection,
           credentialReadinessReport?.state != .projectedButHostCredentialMissing {
            guard canChangeActiveEnvironment else {
                errorMessage = nil
                statusMessage = "GCP credentials are connected. Retry this task."
                return
            }
            projections.removeAll { $0.id == ExecutionEnvironmentCredentialProjection.gcpADCID }
            environment.setCredentialProjections(projections)
            persist(environment)
            forgetCredentialAnswer(for: environment)
            statusMessage = "GCP credentials disconnected"
            return
        }

        guard gcpADCCredentialFileExists else {
            errorMessage = "GCP Application Default Credentials were not found on this Mac."
            return
        }
        projections.removeAll { $0.id == ExecutionEnvironmentCredentialProjection.gcpADCID }
        projections.append(ExecutionEnvironmentCredentialProjection.gcpADC(hostPath: gcpADCHostPath))
        // Connecting here takes back an earlier "not now"; the next launch
        // still asks before a project that has no yes gets the credential.
        environment.allowAgain(ExecutionEnvironmentCredentialProjection.gcpADCID)
        environment.setCredentialProjections(projections)
        if canPatchPinnedTask, !canChangeActiveEnvironment {
            updatePinnedTaskCredentialProjection(environment, alsoUpdateWorkspaceDefault: canRepairCredentialProjection)
            statusMessage = "GCP credentials connected. Retry this task."
        } else {
            persist(environment)
            statusMessage = "GCP credentials connected"
        }
    }

    func buildWorkspaceImage() async {
        guard let workspace, !isPreparingSetupImage, setupCandidate != nil else { return }
        isBuildingImage = true
        // Only the task the person was looking at when they asked is moved to
        // the new image; another can be on screen by the time it is ready.
        let askedTask = selectedTask
        // The files may have changed since the rows were drawn, and the tag
        // says which definition the image holds.
        await reloadDefinitions(of: workspace)
        guard self.workspace === workspace, let request = buildRequest else {
            isBuildingImage = false
            if self.workspace === workspace { await downloadSetupImage(for: askedTask) }
            return
        }
        let builtID = setupCandidate?.id
        errorMessage = nil
        statusMessage = "Building \(request.image)"
        AppLogger.audit(.executionEnvironmentChanged, category: "ExecutionEnvironment", fields: [
            "result": "build_started",
            "image": request.image,
            "dockerfile": request.dockerfilePath
        ], level: .info)
        defer { isBuildingImage = false }

        switch await imageBuilder.buildImage(request) {
        case .success(let summary):
            AppLogger.audit(.executionEnvironmentChanged, category: "ExecutionEnvironment", fields: [
                "result": "build_succeeded",
                "image": summary.image
            ], level: .info)
            await refresh()
            if !candidates.contains(where: { $0.id == builtID && $0.isRunnable }) { noteFailedSetup(builtID) }
            guard self.workspace === workspace, selectedTask === askedTask else { return }
            if let candidate = candidates.first(where: { $0.isRunnable && $0.environment.image == summary.image }),
               canChangeActiveEnvironment {
                selectCandidate(candidate)
                statusMessage = "Image built and selected"
            } else if canChangeActiveEnvironment {
                statusMessage = "Image built. Refresh containers to select it."
            } else {
                statusMessage = "Image built. Select it under Pinned to for the next retry."
            }
        case .failure(let error):
            noteFailedSetup(builtID)
            let detail = error.localizedDescription
            errorMessage = detail
            statusMessage = nil
            switch error {
            case .cliMissing:
                imageInventoryError = .cliMissing
            case .unavailable(let rawDetail):
                imageInventoryError = .unavailable(rawDetail)
            case .unsafeRemoteContext(let detail):
                imageInventoryError = .unsafeRemoteContext(detail)
            case .failed, .timedOut, .cancelled, .launchFailed:
                break
            }
            AppLogger.audit(.executionEnvironmentChanged, category: "ExecutionEnvironment", fields: [
                "result": "build_failed",
                "image": request.image,
                "detail": detail
            ], level: .error)
        }
    }

    private func downloadSetupImage(for askedTask: AgentTask?) async {
        guard let workspace, let candidateID = setupCandidate?.id, let image = setupImage else { return }
        isPreparingImage = true
        defer { isPreparingImage = false }
        errorMessage = nil
        let outcome = await imagePreparer.prepareImage(image)
        AppLogger.audit(.executionEnvironmentChanged, category: "ExecutionEnvironment", fields: [
            "result": (try? outcome.get()) == nil ? "definition_image_prepare_failed" : "definition_image_prepared",
            "image": image
        ], level: .info)
        if case .failure(let error) = outcome {
            noteFailedSetup(candidateID)
            errorMessage = error.localizedDescription
            return
        }
        await refresh()
        guard self.workspace === workspace, selectedTask === askedTask else { return }
        guard canChangeActiveEnvironment else {
            statusMessage = "Image ready. Select it under Pinned to for the next retry."
            return
        }
        if let candidate = candidates.first(where: {
            $0.isRunnable && $0.environment.isProjectDefinition && $0.environment.image == image
        }) {
            selectCandidate(candidate)
            statusMessage = "Image ready and selected"
        }
    }

    private func reloadDefinitions(of workspace: Workspace) async {
        let discovered = await Self.discover(
            primaryPath: workspace.primaryPath, additionalPaths: workspace.additionalPaths, compose: composeReader
        )
        guard self.workspace === workspace else { return }
        // A definition that did not change keeps what is known about its image.
        let known = Dictionary(
            candidates.filter { definedIDs.contains($0.id) }.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first }
        )
        let images = candidates.filter { candidate in
            !discovered.contains { $0.id == candidate.id }
                && (candidate.environment.kind == .dockerImage || candidate.environment.id == selectedEnvironment.id)
        }
        definedIDs = Self.definitionIDs(discovered)
        candidates = discovered.map { known[$0.id] ?? $0 } + images
    }

    private static func definitionIDs(_ discovered: [DockerWorkspaceCandidate]) -> Set<String> {
        Set(discovered.filter(\.environment.isProjectDefinition).map(\.id))
    }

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
            errorMessage = nil
            if let askedTask, !askedTask.isDeleted, (askedTask.modelContext != nil) == askedTaskWasStored,
               askedTask.status == .draft {
                // The workspace's default carries no task's "not now"; the task keeps its own.
                let taskJSON = ExecutionEnvironmentStore.encode(Self.keepingDeclines(of: askedTask, in: environment))
                if askedTask.executionEnvironmentSnapshotJSON != taskJSON {
                    askedTask.executionEnvironmentSnapshotJSON = taskJSON
                    askedTask.updatedAt = Date()
                }
            }
            syncSelectedEnvironment()
            await refresh()
            if selectedTask != nil, !canChangeActiveEnvironment {
                statusMessage = "New tasks will run in \(summary.image)"
            }
            return nil
        }
    }

    func subtitle(for candidate: DockerWorkspaceCandidate) -> String {
        switch candidate.environment.kind {
        case .dockerImage:
            return candidate.environment.image.map {
                candidate.environment.workspaceCommandsRunInsideContainer
                    ? "Run project commands in \($0)"
                    : "Run provider inside \($0)"
            } ?? "Loaded Docker image"
        case .dockerfile:
            return candidate.issue ?? "Dockerfile discovered"
        case .dockerCompose:
            return candidate.issue ?? "Compose file discovered"
        case .devcontainer:
            return candidate.issue ?? "Dev container discovered"
        case .dockerContainer:
            return candidate.environment.containerName.map { "Container \($0)" } ?? "Docker container"
        case .host:
            return "Runs directly on macOS"
        }
    }

    private func persist(_ environment: WorkspaceExecutionEnvironment) {
        let isPinnedTaskRetarget = selectedTask != nil && !canChangeActiveEnvironment
        guard canChangeActiveEnvironment || canRepinPinnedTaskEnvironment else {
            errorMessage = "This pinned task has no alternate loaded Docker environment yet. Build or load an image first."
            AppLogger.audit(.executionEnvironmentChanged, category: "ExecutionEnvironment", fields: [
                "result": "blocked",
                "environment": environment.kind.rawValue,
                "scope": activeScopeLabel
            ], level: .warning)
            return
        }

        // A draft on this Mac is saved as nothing, which would lose a "not now".
        let keepsDecline = selectedTask.map {
            environment.declines(ExecutionEnvironmentCredentialProjection.gcpADCID, for: $0.id)
        } ?? false
        let json = isPinnedTaskRetarget || keepsDecline
            ? ExecutionEnvironmentStore.encodeSnapshot(environment)
            : ExecutionEnvironmentStore.encode(environment)
        if let selectedTask {
            guard selectedTask.executionEnvironmentSnapshotJSON != json else {
                selectedEnvironment = environment
                return
            }
            selectedTask.executionEnvironmentSnapshotJSON = json
            selectedTask.updatedAt = Date()
        } else if let workspace {
            guard workspace.activeExecutionEnvironmentJSON != json else {
                selectedEnvironment = environment
                return
            }
            workspace.activeExecutionEnvironmentJSON = json
            workspace.updatedAt = Date()
        }
        selectedEnvironment = environment
        errorMessage = nil
        if isPinnedTaskRetarget {
            statusMessage = "Next retry will use \(environment.isHost ? "Host" : environment.displayName)"
        }
        AppLogger.audit(.executionEnvironmentChanged, category: "ExecutionEnvironment", fields: [
            "result": isPinnedTaskRetarget ? "pinned_task_environment_updated" : "changed",
            "environment": environment.kind.rawValue,
            "environment_id": environment.id,
            "scope": activeScopeLabel
        ])
    }

    private func updatePinnedTaskCredentialProjection(
        _ environment: WorkspaceExecutionEnvironment,
        alsoUpdateWorkspaceDefault: Bool
    ) {
        guard selectedTask != nil,
              !canChangeActiveEnvironment,
              let selectedTask else {
            persist(environment)
            return
        }

        let json = ExecutionEnvironmentStore.encodeSnapshot(environment)
        selectedTask.executionEnvironmentSnapshotJSON = json
        selectedTask.updatedAt = Date()

        if alsoUpdateWorkspaceDefault, let workspace {
            let workspaceEnvironment = ExecutionEnvironmentStore.decode(workspace.activeExecutionEnvironmentJSON)
            if workspaceEnvironment.id == environment.id {
                workspace.activeExecutionEnvironmentJSON = ExecutionEnvironmentStore.encode(environment)
                workspace.updatedAt = Date()
            }
        }

        selectedEnvironment = environment
        errorMessage = nil
        AppLogger.audit(.executionEnvironmentChanged, category: "ExecutionEnvironment", fields: [
            "result": alsoUpdateWorkspaceDefault
                ? "credential_projection_repaired"
                : "pinned_task_credential_projection_updated",
            "environment": environment.kind.rawValue,
            "environment_id": environment.id,
            "scope": activeScopeLabel,
            "task_id": selectedTask.id.uuidString
        ])
    }

    private func syncSelectedEnvironment() {
        if let selectedTask,
           let snapshot = selectedTask.executionEnvironmentSnapshotJSON,
           !snapshot.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            selectedEnvironment = ExecutionEnvironmentStore.decode(snapshot)
            return
        }
        if let selectedTask, selectedTask.status != .draft || !selectedTask.runs.isEmpty {
            selectedEnvironment = .host
            return
        }
        if let workspace {
            selectedEnvironment = ExecutionEnvironmentStore.decode(workspace.activeExecutionEnvironmentJSON)
        } else {
            selectedEnvironment = .host
        }
    }

    private func imageCandidates(
        for workspace: Workspace,
        images: [DockerImageReference]
    ) -> [DockerWorkspaceCandidate] {
        WorkspacePathPresentation.descriptors(
            primaryPath: workspace.primaryPath,
            additionalPaths: workspace.additionalPaths
        )
        .flatMap { descriptor -> [DockerWorkspaceCandidate] in
            let expectedRepository = DockerWorkspaceDiscoveryService.generatedImageName(for: descriptor.path)
            return images
                .filter {
                    $0.repository == expectedRepository && !ContainerDefinitionFingerprint.isDefinitionTag($0.tag)
                }
                .map { image in
                    DockerWorkspaceCandidate(
                        environment: WorkspaceExecutionEnvironment(
                            id: "image:\(image.name)",
                            kind: .dockerImage,
                            displayName: "\(descriptor.title) Image",
                            sourcePath: descriptor.path,
                            image: image.name,
                            imageDigest: image.imageID
                        ),
                        isRunnable: true,
                        issue: nil
                    )
                }
        }
    }

    /// An image a person named is offered again for as long as the workspace or
    /// the selected task points at it. The folder-name match above only finds
    /// images ASTRA built itself, and the image list leaves out untagged ones,
    /// so the exact-reference check after this decides whether it can be used.
    private func namedImageCandidates() -> [DockerWorkspaceCandidate] {
        [workspaceDefaultEnvironment, selectedEnvironment]
            .compactMap { $0 }
            .filter { ($0.kind == .dockerImage || $0.isProjectDefinition) && $0.image?.isEmpty == false }
            .map { DockerWorkspaceCandidate(environment: $0, isRunnable: true, issue: nil) }
    }

    /// Reads the project's files, so never on the main actor.
    private static func discover(
        primaryPath: String, additionalPaths: [String], compose: any ComposeProjectReading
    ) async -> [DockerWorkspaceCandidate] {
        await Task.detached(priority: .userInitiated) {
            await DockerWorkspaceDiscoveryService.candidates(
                primaryPath: primaryPath, additionalPaths: additionalPaths, compose: compose
            )
        }.value
    }

    /// A project definition is runnable once its image is on this Mac and has a
    /// shell. A plain Dockerfile's image then also says where the checkout goes.
    static func preparedDefinitions(
        _ candidates: [DockerWorkspaceCandidate],
        images: [DockerImageReference],
        readiness: any DockerImageReadinessChecking,
        workspacePathResolver: any DockerImageWorkspacePathResolving
    ) async -> [DockerWorkspaceCandidate] {
        let loaded = Set(images.map { DockerImageReference.canonicalName(for: $0.name) })
        func isLoaded(_ candidate: DockerWorkspaceCandidate) -> Bool {
            guard candidate.environment.isProjectDefinition, let image = candidate.environment.image else { return false }
            // A digest or an ID has no name to list, so Docker is asked about it.
            return image.contains("@") || image.range(of: "^(sha256:)?[0-9a-f]{12,64}$", options: .regularExpression) != nil
                || loaded.contains(DockerImageReference.canonicalName(for: image))
        }
        let validated = await validateImageCandidates(candidates.filter(isLoaded), readiness: readiness)
        var checked: [String: DockerWorkspaceCandidate] = [:]
        for candidate in validated where candidate.isRunnable || candidate.didFailImageCheck {
            checked[candidate.id] = await checkingShell(
                candidate, workspacePathResolver, takesImageFolder: candidate.environment.kind == .dockerfile
            )
        }
        return candidates.map { checked[$0.id] ?? $0 }
    }

    private static func checkingShell(
        _ candidate: DockerWorkspaceCandidate, _ resolver: any DockerImageWorkspacePathResolving, takesImageFolder: Bool
    ) async -> DockerWorkspaceCandidate {
        guard candidate.isRunnable, let image = candidate.environment.image else { return candidate }
        var candidate = candidate
        switch await resolver.workspace(inImage: image) {
        case .folder(let path):
            if takesImageFolder { candidate.environment.containerWorkingDirectory = path }
        case .noShell:
            candidate.failImageCheck(DockerImagePreparationError.noShell(image).localizedDescription)
        case nil:
            candidate.failImageCheck("Docker could not start \(image) to check it. Refresh to try again.")
        }
        return candidate
    }

    nonisolated static let maxConcurrentReadinessChecks = 4

    static func validateImageCandidates(
        _ candidates: [DockerWorkspaceCandidate],
        readiness: any DockerImageReadinessChecking
    ) async -> [DockerWorkspaceCandidate] {
        await Task.detached(priority: .utility) {
            await withTaskGroup(of: (Int, DockerWorkspaceCandidate).self, returning: [DockerWorkspaceCandidate].self) { group in
                var nextIndex = 0
                var results: [(Int, DockerWorkspaceCandidate)] = []

                func addNextCandidate() {
                    guard nextIndex < candidates.count else { return }
                    let index = nextIndex
                    nextIndex += 1
                    let candidate = candidates[index]
                    group.addTask {
                        guard let image = candidate.environment.image else {
                            return (index, candidate)
                        }
                        let report = await readiness.checkImageReadiness(image)
                        var validated = candidate
                        validated.isRunnable = report.isRunnable
                        validated.didFailImageCheck = !report.isRunnable && report.state != .missing
                        validated.issue = report.isRunnable ? nil : report.detail
                        // The candidate's digest came from the `docker image ls`
                        // inventory pass; a mutable tag can be re-pointed between
                        // that listing and this exact-reference check. Persist the
                        // ID readiness actually verified so durable run metadata
                        // identifies the image Docker will really launch.
                        if let verifiedImageID = report.imageID {
                            validated.environment.imageDigest = verifiedImageID
                        }
                        return (index, validated)
                    }
                }

                for _ in 0..<min(maxConcurrentReadinessChecks, candidates.count) {
                    addNextCandidate()
                }
                for await result in group {
                    results.append(result)
                    addNextCandidate()
                }
                return results
                    .sorted { $0.0 < $1.0 }
                    .map(\.1)
            }
        }.value
    }

    private static func deduplicated(_ candidates: [DockerWorkspaceCandidate]) -> [DockerWorkspaceCandidate] {
        var seen: Set<String> = []
        return candidates.filter { candidate in
            guard !seen.contains(candidate.id) else { return false }
            seen.insert(candidate.id)
            return true
        }
    }

    private static func isCredentialProjectionSetupFailure(_ run: TaskRun) -> Bool {
        run.typedStopReason == .credentialProjectionRequired
            && run.inputTokens == 0
            && run.outputTokens == 0
            && run.tokensUsed == 0
            && run.output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && run.fileChanges.isEmpty
    }

    private func shellQuote(_ value: String) -> String {
        "'\(value.replacingOccurrences(of: "'", with: "'\\''"))'"
    }

    /// A saved definition whose files have changed since, shown beside the
    /// current one of the same name.
    private func isEarlierVersion(_ environment: WorkspaceExecutionEnvironment) -> Bool {
        environment.isProjectDefinition && !definedIDs.contains(environment.id) && candidates.contains {
            definedIDs.contains($0.id) && $0.environment.displayName == environment.displayName
        }
    }

    private func environmentOption(
        for environment: WorkspaceExecutionEnvironment,
        isEnabled: Bool,
        subtitleOverride: String? = nil
    ) -> DockerEnvironmentOption {
        DockerEnvironmentOption(
            id: environment.id,
            title: environment.isHost ? "Host" : environment.displayName + (isEarlierVersion(environment) ? " (earlier version)" : ""),
            subtitle: subtitleOverride ?? environmentOptionSubtitle(for: environment),
            iconSystemName: environment.isHost ? "desktopcomputer" : "shippingbox.fill",
            help: environmentOptionHelp(for: environment),
            isSelected: selectedEnvironment.id == environment.id,
            isEnabled: isEnabled,
            environment: environment
        )
    }

    private func environmentOptionSubtitle(for environment: WorkspaceExecutionEnvironment) -> String {
        if environment.isHost {
            return "Run providers directly on macOS"
        }
        if let image = environment.image {
            if environment.workspaceCommandsRunInsideContainer {
                return "Run project commands inside image \(image)"
            }
            return "Run provider inside image \(image)"
        }
        return "Run providers through \(environment.kind.rawValue)"
    }

    private func environmentOptionHelp(for environment: WorkspaceExecutionEnvironment) -> String {
        let scope: String
        if selectedTask == nil {
            scope = "Select this to set the workspace default for new tasks."
        } else if canChangeActiveEnvironment {
            scope = "Select this to set the execution environment for this draft task."
        } else {
            scope = "Select this to change only this pinned task's next retry. Previous run manifests stay unchanged."
        }
        return "\(scope) \(selectedEnvironmentEffect(for: environment))"
    }

    private func selectedEnvironmentEffect(for environment: WorkspaceExecutionEnvironment) -> String {
        if environment.isHost {
            return "ASTRA will launch provider CLIs directly on macOS."
        }
        if let image = environment.image {
            if environment.workspaceCommandsRunInsideContainer {
                let leftOut = (environment.leftOutItems ?? []).map { "\n\($0.item): \($0.reason)" }
                return "ASTRA will keep the AI provider on macOS and route project shell commands through Docker image \(image)."
                    + (leftOut.isEmpty ? "" : "\nNot applied from the project's definition:" + leftOut.joined())
            }
            return "ASTRA will launch provider CLIs with docker run using \(image), mount the workspace into the container, and record that environment on the task."
        }
        return "ASTRA will use the selected container environment when launching provider CLIs."
    }

    /// Disconnecting takes back the person's yes for this project, so the next
    /// run that would connect the credential asks again.
    private func forgetCredentialAnswer(for environment: WorkspaceExecutionEnvironment) {
        guard let workspace, let modelContext = workspace.modelContext else { return }
        ContainerCredentialTrustService.forget(
            folders: [environment.sourcePath, workspace.activeWorkingPath, workspace.primaryPath].compactMap { $0 } + workspace.additionalPaths,
            task: selectedTask, modelContext: modelContext
        )
    }

    private var hasGCPADCProjection: Bool {
        selectedEnvironment.effectiveCredentialProjections.contains {
            $0.id == ExecutionEnvironmentCredentialProjection.gcpADCID
        }
    }

    private var workspaceDefaultEnvironment: WorkspaceExecutionEnvironment? {
        guard let workspace else { return nil }
        return ExecutionEnvironmentStore.decode(workspace.activeExecutionEnvironmentJSON)
    }

    private var pinnedTaskEnvironmentTargets: [WorkspaceExecutionEnvironment] {
        var targets: [WorkspaceExecutionEnvironment] = [.host]
        targets.append(contentsOf: runnableCandidates.map(\.environment))
        if let workspaceDefaultEnvironment,
           workspaceDefaultEnvironment.isContainerized,
           !targets.contains(where: { $0.id == workspaceDefaultEnvironment.id }) {
            targets.append(workspaceDefaultEnvironment)
        }
        return targets
    }

    private var credentialReadinessReport: ExecutionEnvironmentCredentialReadinessReport? {
        guard selectedEnvironment.isContainerized,
              let workspace else {
            return nil
        }
        let task: AgentTask
        if let selectedTask {
            task = selectedTask
        } else {
            task = AgentTask(title: "Credential readiness", goal: "Evaluate Docker credentials", workspace: workspace)
            task.executionEnvironmentSnapshotJSON = ExecutionEnvironmentStore.encode(selectedEnvironment)
        }
        let codeDirectory = selectedEnvironment.sourcePath
            ?? workspace.activeWorkingPath
            ?? workspace.primaryPath
        return ExecutionEnvironmentCredentialReadinessService.evaluate(
            task: task,
            codeDirectory: codeDirectory,
            homeDirectoryPath: homeDirectoryPath,
            fileManager: fileManager
        )
    }

    private var gcpADCHostPath: String {
        ExecutionEnvironmentCredentialProjection.defaultGCPADCHostPath(homeDirectory: homeDirectoryPath)
    }

    private var gcpADCCredentialFilePath: String {
        (gcpADCHostPath as NSString)
            .appendingPathComponent(ExecutionEnvironmentCredentialProjection.gcpADCFileName)
    }

    private var gcpADCCredentialFileExists: Bool {
        var isDirectory = ObjCBool(false)
        return fileManager.fileExists(atPath: gcpADCCredentialFilePath, isDirectory: &isDirectory)
            && !isDirectory.boolValue
    }
}

/// Synthetic inventories have no image to ask.
struct FixedWorkspacePathResolver: DockerImageWorkspacePathResolving {
    var path = ContainerWorkspacePath.fallback
    func workspace(inImage image: String) async -> DockerImageWorkspace? { .folder(path) }
}

private struct ListedImageReadinessChecker: DockerImageReadinessChecking {
    func checkImageReadiness(_ image: String) async -> DockerImageReadiness {
        DockerImageReadiness(
            image: image,
            state: .ready,
            imageID: nil,
            detail: "Synthetic inventory marks this image as ready."
        )
    }
}

/// Synthetic inventories have no Docker to read a Compose file with.
struct MissingComposeReader: ComposeProjectReading {
    func project(files: [String], folder: String) async -> Result<ComposeProject, ComposeReadFailure> {
        .failure(.pluginMissing)
    }
}
