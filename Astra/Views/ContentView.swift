import SwiftUI
import SwiftData
import ASTRACore
import AppKit
import ASTRAModels
import ASTRAPersistence
struct NewWorkspaceDraft: Equatable {
    var name = ""
    var instructions = ""
    var selectedCapabilityIDs: Set<String> = []
    var capabilityConfiguration = OnboardingCapabilityConfiguration()
    var tile = WorkspaceTileChoice()
    var trimmedName: String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    var trimmedInstructions: String {
        instructions.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    var canCreate: Bool {
        !trimmedName.isEmpty && capabilitySetupIssues(githubCLIReady: true).isEmpty
    }
    func capabilitySetupIssues(githubCLIReady: Bool) -> [String] {
        OnboardingCapabilitySetup.configurableOptions.flatMap { option -> [String] in
            guard let packageID = option.packageID,
                  selectedCapabilityIDs.contains(packageID) else {
                return []
            }
            return capabilityConfiguration
                .missingRequirements(for: packageID, githubCLIReady: githubCLIReady)
                .map { "\(option.title): \($0)" }
        }
    }

    mutating func clear() {
        name = ""
        instructions = ""
        selectedCapabilityIDs = []
        capabilityConfiguration = OnboardingCapabilityConfiguration()
        tile = WorkspaceTileChoice()
    }
}

struct ContentView: View {
    @ObservedObject var appUpdateController: AppUpdateController
    let runtime: AppRuntimeController
    @Environment(\.modelContext) var modelContext
    @EnvironmentObject var feedbackRouter: FeedbackReportRouter
    @EnvironmentObject var crashOfferService: FeedbackCrashOfferService
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var workspaceList = WorkspaceListStore()
    @StateObject var sceneSelection = SceneSelectionModel()
    @State var taskOpenResponsivenessScope = UUID()
    @State var screenTransitionCoordinator = ScreenTransitionCoordinator()
    @State private var showingConfigure = false
    @State private var configureInitialTab: ConfigureTab = .capabilities
    @State private var configureFocusItemID: UUID?
    @State private var configureFocusCapabilityPackageID: String?
    @State private var pendingMCPInstallRequest: MCPInstallChatRequest?
    @State private var showingWorkspaceEditor = false
    @State private var showingNewWorkspace = false
    @State var showingSSHEditor = false
    @State private var editingSSHConnection: SSHConnection?
    @State var sshReloadTrigger = 0
    @State private var newWorkspaceDraft = NewWorkspaceDraft()
    @State private var workspaceCapabilityNotice: WorkspaceCapabilityNotice?
    @StateObject var browserSessionStore = ShelfBrowserSessionStore()
    @StateObject var workspacePages = WorkspacePageStore()
    @StateObject var markdownSessionStore = ShelfMarkdownSessionStore()
    @StateObject var querySession = ShelfQuerySession()
    // App Studio is a conversation (center) + a docked live preview (the .appPreview shelf);
    // both observe this one session, so a chat turn updates the preview.
    @StateObject var workspaceAppStudioSession = WorkspaceAppStudioSession()
    @StateObject private var externalRouteStore = AstraExternalRouteStore.shared
    @State private var browserSessionPolicyTaskProjection = BrowserSessionPolicyTaskProjection()
    @State private var showingNewSchedule = false
    @State private var packageImportPresentation = WorkspacePackageImportSheetPresentation()
    @State private var editingSchedule: TaskSchedule?
    @State private var isSearchActive = false
    @State private var renamingWorkspace: Workspace?
    @State private var renameText = ""
    @State private var linkedScheduleWarning: LinkedScheduleWarning?
    @State private var taskDeletionFailure: String?
    @State private var workspaceDeletionFailure: String?
    @State var workspaceArchive = WorkspaceArchiveModel()
    /// The workspace whose letters and color are being chosen.
    @State var tileWorkspace: Workspace?
    @State private var externalRouteNotice = ""
    @State private var runningTaskCount = 0
    @AppStorage(AppStorageKeys.claudePath) private var claudePath = ""
    @AppStorage(AppStorageKeys.copilotPath) private var copilotPath = ""
    @AppStorage(AppStorageKeys.runtimeProviderSettingsRevision) private var runtimeProviderSettingsRevision = 0
    @AppStorage(AppStorageKeys.defaultRuntimeID) private var defaultRuntimeID = TaskExecutionDefaults.runtime.rawValue
    @AppStorage(AppStorageKeys.defaultModel) private var defaultModel = TaskExecutionDefaults.model
    @AppStorage(AppStorageKeys.defaultTokenBudget) private var defaultBudget = TaskExecutionDefaults.tokenBudget
    @AppStorage(AppStorageKeys.claudeProvider) private var claudeProviderRaw = ClaudeProvider.anthropic.rawValue
    @AppStorage(AppStorageKeys.claudeVertexProjectID) private var claudeVertexProjectID = ""
    @AppStorage(AppStorageKeys.claudeVertexRegion) private var claudeVertexRegion = ""
    @AppStorage(AppStorageKeys.claudeVertexOpusModel) private var claudeVertexOpusModel = ""
    @AppStorage(AppStorageKeys.claudeVertexSonnetModel) private var claudeVertexSonnetModel = ""
    @AppStorage(AppStorageKeys.claudeVertexHaikuModel) private var claudeVertexHaikuModel = ""
    @AppStorage(AppStorageKeys.timeoutSeconds) private var timeoutSeconds = 600
    @AppStorage("appUIScale") private var uiScale: Double = 1.0
    @AppStorage(AppStorageKeys.validationModel) private var validationModel = "claude-haiku-4-5-20251001"
    @AppStorage(AppStorageKeys.workspacesRoot) private var workspacesRoot = ""
    @AppStorage(AppStorageKeys.skipPermissions) private var skipPermissions = false
    @AppStorage(AppStorageKeys.defaultAgentPolicyLevel) private var defaultAgentPolicyLevelRaw = AgentPolicyLevel.review.rawValue
    @AppStorage(AppStorageKeys.securityGateDefaultedToReview) private var securityGateDefaultedToReview = false
    @AppStorage(AppStorageKeys.browserPinnedToTask) private var isBrowserPinnedToTask = true
    @AppStorage(AppStorageKeys.markdownPinnedToTask) private var isMarkdownPinnedToTask = true
    @AppStorage("lastSelectedWorkspaceID") private var lastSelectedWorkspaceID = ""
    @AppStorage("lastSelectedWorkspacePath") private var lastSelectedWorkspacePath = ""
    @AppStorage(WorkspaceRecoveryService.recoveryNoticeKey) private var recoveryNotice = ""
    @State private var pendingAppPreviewPolicyRestore = false
    @State private var browserToolbarEngine = ShelfBrowserEngine.embedded
    // MARK: Sidebar Presentation
    /// The single owner of sidebar visibility — docked column, floating overlay
    /// drawer, or collapsed. Replaces the former `splitVisibility` @State plus the
    /// responsive/reveal-settling flags; every width probe and the AppKit split
    /// guard now *propose* changes through this model instead of racing on
    /// `splitVisibility` directly.
    @StateObject private var presentation = SidebarPresentationModel(
        usesWorkspaceBar: WorkspaceNavigationPreferences.isEnabled()
    )
    /// Whether this window shows workspace navigation: the workspace bar, the
    /// header row and the pages of a workspace.
    @StateObject private var workspaceNavigation = WorkspaceNavigationPreviewModel()
    // MARK: Right Panel Presentation
    /// The single owner of right-panel presentation — the workspace context
    /// rail's durable visibility intent plus the transient active shelf item,
    /// or the tabs of each workspace's shelf with workspace navigation.
    /// Replaces the former `isWorkspaceRightRailVisible` persisted flag
    /// (written directly from four independent call sites) and the
    /// `activeWorkspaceCanvasItem` `@State`; every writer now routes through
    /// this model instead of touching either property directly.
    @StateObject var rightPanel = RightPanelPresentationModel(opensClosed: true)
    @StateObject private var sidebarTitlebarCommands = SidebarTitlebarCommandBridge()
    /// Hover state of the show-sidebar toggle, which drives the transient
    /// hover-preview of the overlay drawer (`SidebarPeekContainer`).
    @State private var isSidebarToggleHovered = false
    @State private var newTaskWorktreeIntents = NewTaskWorktreeIntentStore()
    /// Text that a workspace page holds and no task has yet.
    @State private var composerDrafts = WorkspaceComposerDraftStore()
    @State private var workspaceCapabilityRows = WorkspaceShellCapabilityRows()
    @State var workspaceActivity = WorkspaceBarActivityModel()
    @State private var allTasksState = AllTasksPageState()
    @State var capabilityPages = CapabilityPagesState()
    @State var routinePages = RoutinePagesState()
    /// The open folders of each tree, and the document of each Files page.
    @State var workspaceFiles = WorkspaceFilesStore()
    @State var taskDetailsModel = TaskDetailsModel()
    @StateObject var shelfWidth = WorkspaceShelfWidthStore()
    @State var shelfQuery = WorkspaceShelfQuery()
    @State var shelfFocus = WorkspaceShelfFocusRequest()
    @State private var cachedHasCanvasContent = false
    /// Run-once guard for the deferred Sparkle update probe. handleAppear can
    /// fire on more than one .onAppear for the same view instance; this keeps
    /// the ~3s deferral scheduled exactly once. (The controller also guards the
    /// actual probe via hasProbedForUpdates, so this is belt-and-suspenders.)
    @State private var didScheduleUpdateProbe = false
    @State private var didLogStoreScaleSnapshot = false
    @State var didCheckCrashFeedback = false
    @State var pendingCrashFeedbackOffer: FeedbackCrashOffer?
    @State var feedbackErrorMessage: String?
    @State var feedbackHostID = UUID()
    @State private var generatedHTMLDiscoveryTask: Task<Void, Never>?
    @State private var markdownAvailabilityTask: Task<Void, Never>?
    @State private var queryAvailabilityTask: Task<Void, Never>?
    @State private var runtimeModelRefreshTasks: [AgentRuntimeID: Task<Void, Never>] = [:]
    @State private var lastRuntimeModelRefreshSignatures: [AgentRuntimeID: String] = [:]
    @State private var lastGeneratedHTMLDiscoverySignature = ""
    @State private var selectedTaskPreferredHTMLPath = ""
    @State private var selectedTaskHasMarkdownShelfContent = false
    @State private var selectedTaskPreferredMarkdownPath = ""
    @State var selectedTaskHasQueryShelfContent = false
    @State var selectedTaskPreferredQueryPath = ""
    @State private var markdownContentOwner = ShelfContentOwner()
    @State private var queryContentOwner = ShelfContentOwner()
    @State private var cachedShelfAvailabilityPolicy = ShelfAvailabilityPolicy()
    @State private var cachedShelfAvailabilityPolicySignature = ""
    @State private var browserSessionPolicyCache = BrowserSessionPolicyCache()
    @State private var browserSessionPolicyRefreshGate = BrowserSessionPolicyRefreshGate()
    @State private var browserSessionPolicyRefreshTask: Task<Void, Never>?
    /// The last policy this view actually published, kept for telemetry only.
    /// `browserSessionPolicyRefreshGate.policy` cannot answer "did anything
    /// change?" because `begin()` resets it to `.failClosed` at the start of
    /// every refresh, so by the time a refresh finishes the gate has already
    /// forgotten what it was showing.
    ///
    /// Tagged with the session it came from. This view outlives any one task,
    /// so an untagged policy silently becomes the `previous` for whatever the
    /// user switches to next.
    @State private var lastPublishedBrowserSessionPolicy: BrowserSessionPolicyPublication?
    /// First-run flag. Flips to true once the user finishes the
    /// onboarding wizard. Exposed via Settings → "Show Onboarding Again"
    /// so users can replay the guide on demand.
    @AppStorage(AppStorageKeys.hasCompletedOnboarding) private var hasCompletedOnboarding = false
    /// An explicit replay request owns dismissibility. Presentation history
    /// must not silently turn an interrupted first run into a dismissible flow.
    @AppStorage(AppStorageKeys.onboardingReplayRequested) private var onboardingReplayRequested = false
    /// Shared preflight cache — one instance for the whole app run so the
    /// wizard's provider probe warms the cache for the catalog badges
    /// (and vice versa).

    @MainActor
    init(appUpdateController: AppUpdateController, runtime: AppRuntimeController) {
        self.appUpdateController = appUpdateController; self.runtime = runtime
    }

    /// From a store, not a `@Query`: a query of workspaces runs this body on every write of a task.
    var workspaces: [Workspace] { workspaceList.workspaces(in: modelContext) }
    var selectedTask: AgentTask? {
        sceneSelection.selectedTask
    }

    private var selectedWorkspace: Workspace? {
        sceneSelection.selectedWorkspace
    }

    private var selectedWorkspaceApp: WorkspaceApp? {
        sceneSelection.selectedWorkspaceApp
    }

    private var isComposingTask: Bool {
        sceneSelection.isComposingTask
    }

    var usesWorkspaceShell: Bool { workspaceNavigation.isEnabled }

    var openGlobalPage: WorkspaceGlobalPage? { usesWorkspaceShell ? sceneSelection.globalPage : nil }

    /// Moves the owners of the sidebar and of the selection to the other
    /// navigation. Both keep what they remember for the one that leaves.
    private func applyWorkspaceNavigation() {
        presentation.setUsesWorkspaceBar(usesWorkspaceShell)
        rightPanel.setUsesShelfTabs(usesWorkspaceShell)
        connectWorkspacePages()
        if !usesWorkspaceShell { workspaceActivity.stop() }
        if sceneSelection.usesWorkspaceSections != usesWorkspaceShell {
            sceneSelection.usesWorkspaceSections = usesWorkspaceShell
        }
    }

    /// Read-only forward to `RightPanelPresentationModel`. Every write goes
    /// through the model's methods (`presentCanvas`, `setActiveCanvasItem`,
    /// etc.) — never assign this directly.
    var activeWorkspaceCanvasItem: WorkspaceCanvasItem? {
        rightPanel.activeCanvasItem(in: shelfOwner)
    }

    /// Read-only forward to `RightPanelPresentationModel`. Every write goes
    /// through the model's methods (`presentRail`, `dismissRail`,
    /// `setRailPresented`) — never assign this directly.
    var isWorkspaceRightRailVisible: Bool {
        rightPanel.isRailPresented(hasOpenTask: selectedTask != nil)
    }

    private var isComposingWorkspaceApp: Bool {
        sceneSelection.isComposingWorkspaceApp
    }

    var effectiveWorkspace: Workspace? {
        sceneCoordinator.effectiveWorkspace
    }

    var effectiveWorkspaceID: UUID? {
        sceneCoordinator.effectiveWorkspaceID
    }

    /// The workspace of what is on screen: an app can belong to another one
    /// than the selected.
    var shownWorkspace: Workspace? {
        sceneCoordinator.workspace(for: selectedWorkspaceApp) ?? effectiveWorkspace
    }

    private var workspaceAppStudioWorkspace: Workspace? {
        guard let workspaceID = workspaceAppStudioSession.workspaceID else {
            return effectiveWorkspace
        }
        return sceneCoordinator.workspace(id: workspaceID)
    }

    var queryUtilityRuntime: AgentUtilityRuntimeConfiguration {
        let fallbackRuntime = AgentRuntimeAdapterRegistry.registeredRuntime(rawValue: defaultRuntimeID)
        let runtime = AgentRuntimeAdapterRegistry.registeredRuntime(
            rawValue: selectedTask?.runtimeID,
            fallback: fallbackRuntime
        )
        let preferredModel = selectedTask?.model ?? RuntimeModelAvailability.defaultModel(for: runtime)
        return AgentUtilityRuntimeConfiguration(
            runtime: runtime,
            model: RuntimeModelAvailability.normalizedModel(preferredModel, for: runtime),
            providerSettings: providerSettingsSnapshot.providerSettings,
            project: .of(selectedTask, in: effectiveWorkspace)
        )
    }

    private var providerSettingsSnapshot: ProviderSettingsSnapshot {
        RuntimeSettingsSnapshotStore.providerSnapshot(
            claudePath: claudePath,
            copilotPath: copilotPath,
            providerSettingsRevision: runtimeProviderSettingsRevision,
            claudeProviderRaw: claudeProviderRaw,
            // These were hard-coded empty, which was survivable only while
            // nothing read them: the availability check's Vertex branch used to
            // return the three model aliases without looking at the route. Now
            // that it validates the project, a blank here reports "Project ID is
            // required" over a correctly configured Vertex setup — the same kind
            // of lie about configuration state, just inverted.
            vertexProjectID: claudeVertexProjectID,
            vertexRegion: claudeVertexRegion,
            vertexOpusModel: claudeVertexOpusModel,
            vertexSonnetModel: claudeVertexSonnetModel,
            vertexHaikuModel: claudeVertexHaikuModel
        )
    }

    private var workspaceSelectionSignature: String {
        sceneCoordinator.workspaceSelectionSignature
    }

    private var pendingExternalRouteID: UUID? {
        externalRouteStore.pendingRoute?.id
    }

    private var executionSettingsSignature: String {
        [
            providerSettingsSnapshot.signature,
            defaultRuntimeID,
            String(timeoutSeconds),
            validationModel,
            String(skipPermissions),
            defaultAgentPolicyLevelRaw
        ].joined(separator: "|")
    }

    private var selectedTaskBinding: Binding<AgentTask?> {
        Binding(
            get: { selectedTask },
            set: { setSelectedTask($0) }
        )
    }

    private var selectedWorkspaceBinding: Binding<Workspace?> {
        Binding(
            get: { selectedWorkspace },
            set: { selectWorkspaceFromSidebar($0) }
        )
    }

    private var renameWorkspaceAlertBinding: Binding<Bool> {
        Binding(
            get: { renamingWorkspace != nil },
            set: { isPresented in
                if !isPresented {
                    renamingWorkspace = nil
                }
            }
        )
    }

    var currentBrowserSession: ShelfBrowserSession {
        if usesWorkspaceShell { return workspacePages.emptySession }
        let policy = currentBrowserSessionPolicy
        return browserSessionStore.session(
            for: selectedTask?.id,
            pinnedToTask: isBrowserPinnedToTask,
            enabledBrowserAdapters: policy.enabledBrowserAdapters,
            githubReadOnlyMode: policy.githubReadOnlyMode,
            taskOwnerID: selectedTask?.persistentModelID,
            workspace: shelfOwner
        )
    }
    private var currentMarkdownSession: ShelfMarkdownSession {
        if usesWorkspaceShell { return workspaceDocuments }
        return markdownSessionStore.session(
            for: selectedTask?.id,
            workspaceID: effectiveWorkspaceID,
            pinnedToTask: isMarkdownPinnedToTask,
            taskOwnerID: selectedTask?.persistentModelID,
            workspaceOwnerID: effectiveWorkspace?.persistentModelID
        )
    }
    private var currentBrowserSessionPolicy: BrowserSessionPolicy {
        browserSessionPolicyRefreshGate.policy
    }
    private var browserSessionPolicyRefreshTriggerSignature: String {
        let workspace = selectedTask?.workspace ?? effectiveWorkspace
        let catalogRevision = workspace.map {
            BrowserSessionPolicyContext.CatalogPolicyInput(workspace: $0).signature
        } ?? "no-policy"
        let environmentJSON = selectedTask?.executionEnvironmentSnapshotJSON
            ?? workspace?.activeExecutionEnvironmentJSON
            ?? "host"
        return BrowserSessionPolicyRefreshTrigger(
            taskOwnerID: selectedTask?.persistentModelID, workspaceOwnerID: workspace?.persistentModelID,
            taskID: selectedTask?.id, workspaceID: workspace?.id,
            enabledCapabilityIDs: normalizedEnabledCapabilityIDs(for: selectedTask),
            taskRevision: BrowserSessionPolicyContext.taskPolicyRevision(for: selectedTask),
            workspaceRevision: [workspaceSelectionSignature, catalogRevision].joined(separator: ":"),
            environmentRevision: environmentJSON
        ).rawValue
    }
    private func normalizedEnabledCapabilityIDs(for task: AgentTask?) -> [String] {
        (task?.workspace?.enabledCapabilityIDs ?? [])
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .sorted()
    }
    var browserPinnedToTaskBinding: Binding<Bool> {
        Binding(
            get: { isBrowserPinnedToTask },
            set: setBrowserPinnedToTask
        )
    }

    private var markdownPinnedToTaskBinding: Binding<Bool> {
        Binding(
            get: { isMarkdownPinnedToTask },
            set: setMarkdownPinnedToTask
        )
    }
    private var selectedTaskUnreadSignature: String {
        guard let selectedTask else { return "" }
        let unread = selectedTask.unreadAt?.timeIntervalSince1970 ?? 0
        return "\(selectedTask.id.uuidString):\(unread)"
    }

    var hasWorkspaceCanvasContent: Bool { cachedHasCanvasContent }

    private var hasOpenTaskThread: Bool {
        // A page with the composer is a place to start a task, also before a
        // person asks for a new one.
        selectedTask != nil || isComposingTask
            || (usesWorkspaceShell && sceneSelection.newTaskComposerWorkspaceID != nil)
    }

    var shelfAvailabilityPolicy: ShelfAvailabilityPolicy {
        guard cachedShelfAvailabilityPolicySignature == shelfAvailabilityPolicyRefreshSignature else {
            return loadingShelfAvailabilityPolicy
        }
        return cachedShelfAvailabilityPolicy
    }

    private var loadingShelfAvailabilityPolicy: ShelfAvailabilityPolicy {
        shelfAvailabilityPolicyWorkspaceHasEnabledPacks
            ? .loadingForPackEnabledWorkspace()
            : ShelfAvailabilityPolicy()
    }

    private var shelfAvailabilityPolicyRefreshSignature: String {
        guard let workspace = effectiveWorkspace else { return "no-workspace" }
        let enabledPacks = workspace.enabledPackIDs
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .sorted()
            .joined(separator: ",")
        let overrides = workspace.shelfVisibilityOverrides
            .sorted { $0.key < $1.key }
            .map { "\($0.key)=\($0.value)" }
            .joined(separator: ",")
        return [
            workspace.id.uuidString,
            enabledPacks,
            overrides
        ].joined(separator: "|")
    }

    private var shelfAvailabilityPolicyWorkspaceHasEnabledPacks: Bool {
        effectiveWorkspace?.enabledPackIDs.contains {
            !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        } ?? false
    }

    private var shelfAvailabilityContext: ShelfAvailabilityPolicy.Context {
        ShelfAvailabilityPolicy.Context(
            // The shelf with tabs is there on every page of a workspace.
            hasOpenTaskThread: hasOpenTaskThread || shelfOwner != nil,
            hasWorkspaceContext: effectiveWorkspace != nil,
            hasPlanContent: hasWorkspaceCanvasContent,
            hasFilesShelfContent: selectedTaskHasMarkdownShelfContent,
            hasQueryShelfContent: selectedTaskHasQueryShelfContent,
            isComposingWorkspaceApp: isComposingWorkspaceApp,
            activeShelfID: activeWorkspaceCanvasItem?.shelfID
        )
    }

    private var topRightActions: WorkspaceTopRightActions {
        let policy = shelfAvailabilityPolicy
        let context = shelfAvailabilityContext
        return WorkspaceTopRightActions(
            hasWorkspace: effectiveWorkspace != nil,
            canShowPlanShelf: policy.isToolbarAvailable(.plan, in: context),
            canShowTextShelf: policy.isToolbarAvailable(.files, in: context),
            canShowBrowserShelf: policy.isToolbarAvailable(.browser, in: context),
            canShowQueryShelf: policy.isToolbarAvailable(.query, in: context),
            canShowAppPreviewShelf: policy.isToolbarAvailable(.appPreview, in: context),
            activeCanvasItem: activeWorkspaceCanvasItem,
            browserEngine: browserToolbarEngine,
            isRightRailVisible: isWorkspaceRightRailVisible
        )
    }

    private var isWorkspaceCanvasPresented: Bool {
        activeWorkspaceCanvasItem != nil
    }

    /// Whether a right-side panel (the workspace inspector rail or a canvas shelf)
    /// is currently presented. Fed into `SidebarPresentationModel` so it can decide
    /// whether the sidebar docks alongside it or presents as an overlay drawer.
    private var hasRightSidePanelPresented: Bool {
        rightPanel.hasAnyPanelPresented(
            hasWorkspace: effectiveWorkspace != nil, hasOpenTask: selectedTask != nil, shelfOwner: shelfOwner
        )
    }

    private var panelTransitionAnimation: Animation? {
        AstraMotion.rightPanel(reduceMotion: reduceMotion)
    }

    private var sidebarCollapseAnimation: Animation? {
        SidebarColumnLayout.collapseAnimation(reduceMotion: reduceMotion)
    }

    private var sidebarCollapseTransition: AnyTransition {
        SidebarColumnLayout.collapseTransition(reduceMotion: reduceMotion)
    }

    private var rightRailInspectorBinding: Binding<Bool> {
        Binding(
            get: {
                effectiveWorkspace != nil && isWorkspaceRightRailVisible
            },
            set: setRightRailPresented
        )
    }

    private var onboardingSheetBinding: Binding<Bool> {
        OnboardingPresentationBindings.sheet(
            hasCompletedOnboarding: $hasCompletedOnboarding,
            replayRequested: $onboardingReplayRequested,
            isUITestingSeededLaunch: isUITestingSeededLaunch
        )
    }

    private var onboardingCompletionBinding: Binding<Bool> {
        OnboardingPresentationBindings.completion(
            hasCompletedOnboarding: $hasCompletedOnboarding,
            replayRequested: $onboardingReplayRequested
        )
    }

    /// Feeds window width and right-panel presence into the presentation model.
    /// The model is the only thing that turns those inputs into sidebar visibility.
    private var sidebarLayoutObserver: SidebarLayoutObserver {
        SidebarLayoutObserver(
            hasRightSidePanel: hasRightSidePanelPresented,
            onWidthChanged: { presentation.setResponsiveWidth($0) },
            onRightSidePanelChanged: { presentation.setHasRightSidePanel($0) }
        )
    }

    /// The split view is ALWAYS mounted — the sidebar is hidden by collapsing the
    /// column (`columnVisibility`), never by swapping the whole layout out. That
    /// keeps the `NavigationSplitView` (the sole renderer of the column-visibility
    /// binding) live at all times, so a "show sidebar" can never be a dead write.
    private var rootLayout: some View {
        splitLayout
    }

    private var splitLayout: some View {
        NavigationSplitView(columnVisibility: presentation.columnVisibilityBinding()) {
            sidebarArea
        } detail: {
            detailColumn
        }
        .navigationSplitViewStyle(.balanced)
    }

    /// The sidebar's content, free of any `NavigationSplitView` sizing modifiers,
    /// so it can be reused verbatim by both the docked column (`sidebarArea`) and
    /// the floating overlay drawer (`SidebarPeekContainer`) — both wrapping it in
    /// the same `SidebarSurface` so the two never diverge in style.
    private var sidebarContent: some View {
        TaskSidebarContainerView(
            appUpdateController: appUpdateController,
            selectedTask: selectedTaskBinding,
            taskQueue: runtime.taskQueue,
            workspaces: workspaces,
            selectedWorkspace: selectedWorkspaceBinding,
            onNewTask: { startComposingTask(in: $0) },
            onOpenWorkspaceConfiguration: openWorkspaceConfiguration,
            onRunQueue: runQueue,
            onRunTask: runSingleTask,
            onToggleDone: toggleDone,
            onCancelTask: cancelTask,
            onRetryTask: retryTask,
            onDeleteTask: requestDeleteTask,
            onEditWorkspace: beginEditingWorkspace,
            onShowConfigure: openCapabilitiesManager,
            onDeleteWorkspace: deleteWorkspace,
            onRestoreWorkspace: { workspaceArchive.restore($0) },
            onRenameWorkspace: beginRenamingWorkspace,
            onNewSchedule: showNewSchedule,
            onEditSchedule: beginEditingSchedule,
            onNewApp: { startWorkspaceAppStudio() },
            onOpenWorkspaceApp: setSelectedWorkspaceApp,
            selectedWorkspaceApp: selectedWorkspaceApp
        )
    }

    /// What the sidebar column holds: the task sidebar, or the workspace bar.
    @ViewBuilder
    private var sidebarColumn: some View {
        if usesWorkspaceShell {
            WorkspaceShellSidebar(isNarrow: presentation.isBarNarrow, onHideNames: { presentation.toggle() }) {
                workspaceBar
            }
        } else {
            SidebarSurface(style: .docked) {
                sidebarContent
            }
        }
    }

    private var workspaceBar: some View {
        WorkspaceBarContainerView(
            appUpdateController: appUpdateController,
            activityModel: workspaceActivity,
            workspaces: workspaces.filter(\.isLive),
            selectedWorkspace: selectedWorkspace,
            globalPage: openGlobalPage,
            isNarrow: presentation.isBarNarrow,
            onShowNames: { presentation.toggle() },
            onOpenWorkspace: { selectWorkspaceFromSidebar($0) },
            onSearch: { isSearchActive.toggle() },
            onOpenAllTasks: openAllTasks,
            onOpenAllCapabilities: openAllCapabilities,
            onNewWorkspace: { createWorkspace() },
            onImportWorkspace: importWorkspace,
            onNewTask: { startComposingTask(in: $0) },
            onOpenApps: { openWorkspaceSection(.apps, in: $0) },
            onEditWorkspace: beginEditingWorkspace,
            onShowConfigure: openCapabilitiesManager,
            onRenameWorkspace: beginRenamingWorkspace,
            onChangeTile: { tileWorkspace = $0 },
            archive: workspaceArchive
        )
        .equatable()
    }

    private var sidebarArea: some View {
        sidebarColumn
        .background {
            GeometryReader { proxy in
                Color.clear
                    .onAppear {
                        presentation.noteColumnWidth(proxy.size.width)
                    }
                    .onChange(of: proxy.size.width) {
                        presentation.noteColumnWidth(proxy.size.width)
                    }
            }
            SidebarSplitViewGuard(
                minimumExpandedWidth: presentation.columnWidths.minimum,
                isRevealInProgress: presentation.isSettling,
                columnColor: usesWorkspaceShell ? Stanford.workspaceBarBackgroundNSColor : Stanford.sidebarNSColor,
                widthRequest: presentation.columnWidthRequest,
                onReadableWidth: { presentation.noteReadableSplitSubviewWidth($0) },
                onWidthRequestHandled: { presentation.noteColumnWidthRequestHandled($0) },
                onCollapse: { presentation.proposeCompressedCollapse() }
            )
            .frame(width: 0, height: 0)
        }
        .clipped()
        // The workspace bar draws in the title bar too, so the clip has to
        // reach the top of the window.
        .ignoresSafeArea(.container, edges: usesWorkspaceShell ? .top : [])
        // The leading titlebar accessory (AstraLeadingCommandBar) owns the only
        // sidebar toggle; drop NavigationSplitView's built-in one.
        .toolbar(removing: .sidebarToggle)
        .transition(sidebarCollapseTransition)
        .animation(sidebarCollapseAnimation, value: presentation.columnVisibility)
        // MUST stay the outermost modifier on the column root: with `.clipped()`
        // interposed between this and `.toolbar(removing:)`, NavigationSplitView
        // drops the whole min/ideal/max spec — the divider then drags to any
        // width and the sub-minimum guard collapse fires mid-drag.
        .navigationSplitViewColumnWidth(
            min: presentation.columnWidths.minimum,
            ideal: presentation.columnWidths.ideal,
            max: presentation.columnWidths.maximum
        )
    }

    @ViewBuilder
    private var detailColumn: some View {
        if !usesWorkspaceShell {
            detailArea
                .modifier(WorkspaceArchiveScope(workspace: shownWorkspace))
                .environment(\.restoreWorkspaceKeepingTask, restoreWorkspaceKeepingTask)
        } else if let page = openGlobalPage {
            switch page {
            case .allTasks: allTasksColumn
            case .allCapabilities: allCapabilitiesColumn
            }
        } else if let workspace = shownWorkspace {
            workspaceShellDetail { panels in
                WorkspaceShellHeader(
                    workspace: workspace,
                    section: sceneSelection.workspaceSection,
                    openTask: selectedTask,
                    isDetailsShown: panels.showsDetails,
                    activityModel: workspaceActivity,
                    capabilityRows: workspaceCapabilityRows,
                    contextDrafts: .shared,
                    routines: routinePages,
                    actions: workspaceShellHeaderActions(isDetailsShown: panels.showsDetails)
                )
            }
        } else {
            workspaceShellDetail { _ in WorkspaceShellEmptyHeader(openTask: selectedTask) }
        }
    }

    /// No task and no workspace is open here, so the row has none of the
    /// buttons that need one.
    private var allTasksColumn: some View {
        WorkspaceShellDetail(
            header: AllTasksHeader(
                state: allTasksState,
                workspaces: workspaces.filter(\.isLive),
                onNewTask: { startComposingTask(in: $0) }
            ),
            trailing: EmptyView()
        ) {
            VStack(spacing: 0) {
                topNoticeBanners
                AllTasksPageWithReasons(
                    model: workspaceActivity,
                    state: allTasksState,
                    actions: AllTasksActions(
                        openTask: openExistingTask,
                        openWorkspace: { openWorkspaceSection(.tasks, in: $0) }
                    )
                )
                .equatable()
            }
        }
        // For the Window menu, where the bar gives the name of the workspace.
        .navigationTitle(WorkspaceBarAllTasksRow.title)
    }

    private func workspaceShellDetail<Header: View & Equatable>(
        header: @escaping (WorkspaceSidePanelWidths) -> Header
    ) -> some View {
        WorkspaceShellPanels(
            request: sidePanelRequest,
            isShelfWide: rightPanel.isShelfWide,
            shelfWidth: shelfWidth,
            onShowShelf: shelfOwner == nil ? nil : showShelf,
            header: header
        ) {
            VStack(spacing: 0) {
                topNoticeBanners.keepsRoomForSidePanels()
                WorkspaceArchiveBandSlot(
                    workspace: shownWorkspace,
                    restore: { workspaceArchive.restore($0, keeping: selectedTask) },
                    askToDelete: workspaceArchive.requestDeleteForever
                )
                detailArea
            }
        } details: {
            taskDetails
        } shelf: {
            workspaceShelf(isBesideContextPage: sceneSelection.workspaceSection == .context && selectedTask == nil)
        }
        .modifier(WorkspaceArchiveScope(workspace: shownWorkspace))
        .environment(\.restoreWorkspaceKeepingTask, restoreWorkspaceKeepingTask)
        .environment(\.unsentTaskText, composerDrafts)
        .modifier(workspacePagesScope)
        // Not `onChange`: a document that comes and goes in one frame counts too.
        .onReceive(workspaceDocuments.$documents) { [owner = shelfOwner] documents in
            reconcileShelf(of: owner, with: documents)
        }
    }

    /// The button acts on what is on screen: in a narrow window the shelf can
    /// have the place of the details that the person asked for.
    private func workspaceShellHeaderActions(isDetailsShown: Bool) -> WorkspaceShellHeaderActions {
        WorkspaceShellHeaderActions(
            openSection: { openWorkspaceSection($0) },
            newTask: { startComposingTask() },
            renameWorkspace: beginRenamingWorkspace,
            editWorkspace: { _ in showWorkspaceEditor() },
            archiveWorkspace: workspaceArchive.requestArchive,
            restoreWorkspace: { workspaceArchive.restore($0) },
            deleteWorkspaceForever: workspaceArchive.requestDeleteForever,
            openTask: openExistingTask,
            toggleTaskDone: toggleDone,
            toggleDetails: { setRightRailPresented(!isDetailsShown) },
            runTask: runSingleTask,
            cancelTask: cancelTask,
            cancelQueuedMessage: { task, requestID in
                runtime.taskQueue.cancelTurnRequest(id: requestID, workspace: task.workspace, modelContext: modelContext)
            },
            retryTask: retryTask,
            deleteTask: requestDeleteTask,
            runRoutine: runRoutine
        )
    }

    private var workspaceShellPages: WorkspaceShellPages? {
        guard usesWorkspaceShell else { return nil }
        return WorkspaceShellPages(
            section: sceneSelection.workspaceSection,
            startsWithCursor: sceneSelection.sectionStartsWithCursor,
            sectionRequest: sceneSelection.sectionRequest,
            composerFocusRequest: sceneSelection.composerFocusRequest,
            composerDrafts: composerDrafts,
            contextDrafts: .shared,
            capabilityRows: workspaceCapabilityRows,
            capabilities: workspaceCapabilityRoutes,
            openedCapability: openedCapability,
            routines: routinePages,
            routineActions: routinePageActions,
            files: workspaceFiles,
            documents: workspaceDocuments,
            onOpenGeneratedFile: openGeneratedFile,
            // Overview opens Context with a button that says Edit or Write.
            onOpenSectionFromOverview: { openWorkspaceSection($0, startsWithCursor: $0 == .context) }
        )
    }

    @ViewBuilder
    private var detailArea: some View {
        switch detailPresentation {
        case .workspaceApp:
            if let app = selectedWorkspaceApp {
                workspaceAppDetailArea(app: app).keepsRoomForSidePanels()
            } else {
                taskAndHomeDetailArea
            }
        default:
            taskAndHomeDetailArea
        }
    }

    private var detailPresentation: ContentDetailPresentation {
        ContentDetailPresentation.resolve(
            selectedTask: selectedTask,
            effectiveWorkspace: shownWorkspace,
            isComposingTask: isComposingTask,
            selectedWorkspaceApp: selectedWorkspaceApp,
            isComposingWorkspaceApp: isComposingWorkspaceApp,
            isShowingWorkspaceConfiguration: sceneSelection.isShowingWorkspaceConfiguration,
            usesWorkspaceSections: usesWorkspaceShell,
            isArchived: startsNothing(in: shownWorkspace)
        )
    }

    private var taskAndHomeDetailArea: some View {
        ContentDetailAreaView(
            selectedTask: selectedTask,
            taskOpenResponsivenessScope: taskOpenResponsivenessScope,
            filesShelfResponsivenessScope: taskOpenResponsivenessScope,
            effectiveWorkspace: effectiveWorkspace,
            detailPresentation: detailPresentation,
            shellPages: workspaceShellPages,
            screenTransitionCoordinator: screenTransitionCoordinator,
            taskQueue: runtime.taskQueue,
            browserSession: currentBrowserSession,
            isBrowserPinnedToTask: browserPinnedToTaskBinding,
            // Observed there for the old panel. With tabs nothing writes into this
            // one, so a letter on the Files page does not build the page again.
            markdownSession: usesWorkspaceShell
                ? markdownSessionStore.session(for: nil, workspaceID: nil, pinnedToTask: false)
                : currentMarkdownSession,
            isMarkdownPinnedToTask: markdownPinnedToTaskBinding,
            querySession: querySession,
            queryUtilityRuntime: queryUtilityRuntime,
            sshReloadTrigger: sshReloadTrigger,
            isConfigurationPresented: showingConfigure,
            isRightRailPresented: rightRailInspectorBinding,
            activeCanvasItem: workspaceCanvasItemBinding,
            isPlanCanvasVisible: activeWorkspaceCanvasItem == .plan,
            onQuickRun: handleQuickRunTask,
            onTaskCreated: handleTaskCreated,
            onAddSSHConnection: { showingSSHEditor = true },
            onManageSkills: openSkillsManager,
            onRunTask: runSingleTask,
            onCancelTask: cancelTask,
            onRetryTask: retryTask,
            onResumeTask: resumeTask,
            onApproveTask: approveTask,
            onOpenPlan: openPlanCanvas,
            onToggleDone: toggleDone,
            onMoveToDraft: moveTaskToDraft,
            onForkTask: { setSelectedTask($0) },
            onCreateTask: { startComposingTask() },
            onOpenWorkspaceApp: setSelectedWorkspaceApp,
            onOpenTask: openExistingTask,
            onDeleteTask: requestDeleteTask,
            onSetDoneState: setDoneState,
            onSetManyDone: setManyDone,
            onRunQueue: runQueue,
            onConfigure: openCapabilitiesManager,
            onNewSchedule: showNewSchedule,
            onEditSchedule: beginEditingSchedule,
            onManageCapabilities: openCapabilitiesManager,
            onEditWorkspace: showWorkspaceEditor,
            onOpenConfigureTab: openConfigureTab,
            onOpenCapabilityPackage: openCapabilityPackage,
            onNewSSHConnection: showSSHConnectionEditor,
            onEditSSHConnection: beginEditingSSHConnection,
            onCreateWorkspace: createWorkspace,
            onImportWorkspace: importWorkspace,
            onOpenGeneratedFile: openGeneratedFile,
            canOpenGeneratedFileInShelf: canOpenGeneratedFileInShelf,
            onOpenWorkspaceFile: openWorkspaceFileInShelf,
            studioSession: workspaceAppStudioSession,
            onStartWorkspaceAppStudio: { prompt in startWorkspaceAppStudio(initialPrompt: prompt) },
            onStartMCPInstallReview: { request in pendingMCPInstallRequest = request },
            onReportProblem: presentTaskFeedback,
            onPublishApp: { seed in publishWorkspaceAppFromStudio(seedSampleData: seed) },
            onDraftChanged: { WorkspaceAppStudioDraftAutosaveCoordinator.autosave(session: workspaceAppStudioSession, preferredWorkspace: effectiveWorkspace, modelContext: modelContext) },
            onCancelStudio: { cancelWorkspaceAppStudio() }
        )
    }

    // MARK: - F7 Workspace App surfaces

    @ViewBuilder
    private func workspaceAppDetailArea(app: WorkspaceApp) -> some View {
        let appWorkspace = sceneCoordinator.workspace(for: app)
        WorkspaceAppDetailView(
            app: app,
            workspace: appWorkspace,
            onOpenStudio: { manifest in startWorkspaceAppStudio(existingManifest: manifest, workspace: appWorkspace) },
            onRefresh: {},
            onExportPackage: {
                guard let workspace = appWorkspace else { throw WorkspaceAppUIError.exportUnavailableFromDetail }
                return try WorkspaceAppPackageExporter().exportTemplatePackage(app: app, workspace: workspace).packageURL
            },
            onRunAction: { action, manifest, input in
                try await runWorkspaceAppAction(app: app, action: action, manifest: manifest, input: input)
            }, onDeleted: { setSelectedWorkspaceApp(nil) }
        )
        .id(app.id)
    }

    private func startWorkspaceAppStudio(
        existingManifest: WorkspaceAppManifest? = nil,
        initialPrompt: String? = nil,
        workspace targetWorkspace: Workspace? = nil
    ) {
        let studioWorkspace = targetWorkspace ?? effectiveWorkspace
        guard !startsNothing(in: studioWorkspace) else { return }
        applySceneSelectionIntent {
            sceneSelection.composeApp(workspace: studioWorkspace)
        }
        if let workspace = studioWorkspace {
            workspaceAppStudioSession.reset(for: workspace, existingManifest: existingManifest, initialPrompt: initialPrompt)
        }
        let appPreviewItem = WorkspaceCanvasPolicyTransition.itemAfterAppStudioStart(
            policy: shelfAvailabilityPolicy,
            context: shelfAvailabilityContext
        )
        pendingAppPreviewPolicyRestore = appPreviewItem == nil
        // The tabs of the workspace stay as they are until there is a preview.
        if usesWorkspaceShell, appPreviewItem == nil { return }
        setActiveWorkspaceCanvasItem(appPreviewItem, intent: .transient, hidesRail: true)
    }

    /// Leave the Studio without publishing: drop the composer, collapse the preview, cancel gen.
    private func cancelWorkspaceAppStudio() {
        workspaceAppStudioSession.cancelGeneration()
        sceneSelection.clearWorkspaceAppSurface()
        pendingAppPreviewPolicyRestore = false
        closeAppPreview()
    }

    private func closeAppPreview() {
        // Its tab can be there while another one is selected.
        if usesWorkspaceShell { commitWorkspaceCanvasItemChange { rightPanel.dropAppPreviewTabs() } }
        else if activeWorkspaceCanvasItem == .appPreview { setActiveWorkspaceCanvasItem(nil, intent: .transient) }
    }

    private func toggleAppPreviewCanvas() {
        if activeWorkspaceCanvasItem == .appPreview {
            pendingAppPreviewPolicyRestore = false
            animatePanelChange {
                setActiveWorkspaceCanvasItem(nil, intent: .transient)
            }
        } else {
            guard canPresentWorkspaceCanvasItem(.appPreview) else { return }
            pendingAppPreviewPolicyRestore = false
            animatePanelChange {
                setActiveWorkspaceCanvasItem(.appPreview, intent: .transient, hidesRail: true)
            }
        }
    }

    /// Publish the session's current draft (called from the chat header's Publish button).
    private func publishWorkspaceAppFromStudio(seedSampleData: Bool) {
        guard let workspace = workspaceAppStudioWorkspace,
              let draft = workspaceAppStudioSession.draft else { return }
        do {
            try publishWorkspaceApp(draft, seedSampleData: seedSampleData, workspace: workspace)
        } catch {
            AppLogger.error("App Studio publish failed: \(error)", category: "WorkspaceApps")
            workspaceAppStudioSession.notePublishFailure((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
        }
    }

    private func setSelectedWorkspaceApp(_ app: WorkspaceApp?) {
        // A draft opens in the Studio, which has nothing to do in an archived workspace.
        if app?.lifecycleStatus == .draft, startsNothing(in: sceneCoordinator.workspace(for: app)) { return }
        let draftResolution = WorkspaceAppStudioDraftOpenResolver.resolve(app: app, workspaces: workspaces, fallbackWorkspace: effectiveWorkspace)
        if case .routed(let route) = draftResolution {
            startWorkspaceAppStudio(existingManifest: route.manifest, workspace: route.workspace)
            return
        }
        if case .failed(let failure) = draftResolution {
            applySceneSelectionIntent {
                sceneSelection.clear()
            }
            if let workspace = failure.workspace ?? effectiveWorkspace {
                startWorkspaceAppStudio(workspace: workspace)
                workspaceAppStudioSession.noteDraftOpenFailure(appName: app?.name ?? "this draft app", detail: failure.detail)
            } else {
                closeAppPreview()
            }
            return
        }
        closeAppPreview()
        applySceneSelectionIntent {
            sceneSelection.openApp(app, workspace: sceneCoordinator.workspace(for: app))
        }
    }

    private func runWorkspaceAppAction(
        app: WorkspaceApp,
        action: WorkspaceAppActionSpec,
        manifest: WorkspaceAppManifest,
        input: WorkspaceAppActionInput
    ) async throws -> WorkspaceAppActionExecutionResult {
        guard let workspace = sceneCoordinator.workspace(for: app) else {
            throw WorkspaceAppUIError.noWorkspace
        }
        let appID = app.id
        let bindings = (try? modelContext.fetch(
            FetchDescriptor<WorkspaceAppDependencyBinding>()
        ))?.filter { $0.appID == appID } ?? []
        // Route through the ASYNC executor so a workflow action that contains a
        // connector `capability.read` step resolves on the live async client
        // instead of hitting the unavailable synchronous one.
        return try await WorkspaceAppActionExecutor().executeAsync(
            actionID: action.id,
            app: app,
            workspace: workspace,
            manifest: manifest,
            dependencyBindings: bindings,
            input: input,
            modelContext: modelContext
        )
    }

    private func publishWorkspaceApp(_ draft: WorkspaceAppStudioDraft, seedSampleData: Bool = false, workspace: Workspace) throws {
        let allApps = (try? modelContext.fetch(FetchDescriptor<WorkspaceApp>())) ?? []
        let service = WorkspaceAppService()
        let result: WorkspaceAppCreationResult
        let isNewApp: Bool
        let target: Workspace   // the workspace the published app actually lives in
        if let editingID = workspaceAppStudioSession.editingAppLogicalID {
            // Editing: update the app IN ITS OWN workspace (found by logical id, preferring the
            // session's workspace) — NOT the currently-selected one, which may differ. Version in place,
            // no forked sibling. If it's truly gone, fail loudly rather than recreating it empty.
            let sessionWS = workspaceAppStudioSession.workspaceID
            guard let existing = allApps.first(where: { $0.logicalID == editingID && $0.workspaceID == sessionWS }) ?? allApps.first(where: { $0.logicalID == editingID }),
                  let appWorkspace = ((try? modelContext.fetch(FetchDescriptor<Workspace>())) ?? []).first(where: { $0.id == existing.workspaceID }) else {
                throw WorkspaceAppServiceError.fileOperationFailed("The app you were editing no longer exists. Use Save as a Copy to keep your changes.")
            }
            let isDraftFirstPublish = existing.lifecycleStatus == .draft && existing.latestVersionNumber == 0
            target = appWorkspace
            result = try service.updateApp(existing, manifest: draft.manifest, in: appWorkspace, modelContext: modelContext, status: .published, persistence: .saveOnly)
            isNewApp = isDraftFirstPublish
        } else {
            // New app: create in the selected workspace, deduping the logical id within it.
            target = workspace
            let manifest = WorkspaceAppStudioBuilder.manifestForPublishing(draft.manifest, existingLogicalIDs: Set(allApps.filter { $0.workspaceID == workspace.id }.map(\.logicalID)))
            result = try service.createApp(manifest: manifest, in: workspace, modelContext: modelContext, status: .published, persistence: .saveOnly)
            isNewApp = true
        }
        // Flush the build journal + snapshot the version (best-effort) into the app's OWN workspace.
        WorkspaceAppStudioJournalService().save(workspaceAppStudioSession.journal, appID: result.app.logicalID, workspacePath: target.primaryPath)
        workspaceAppStudioSession.cancelGeneration()
        do {
            let publishedData = try WorkspaceAppService.encodeManifest(result.manifest)
            try WorkspaceAppVersionService().recordPublish(app: result.app, manifestData: publishedData, validated: true, in: target, modelContext: modelContext)
        } catch {
            WorkspacePersistenceCoordinator.saveAndAutoExport(workspace: target, modelContext: modelContext)
            AppLogger.error("Workspace app published but version snapshot failed: \(error)", category: "WorkspaceApps")
        }
        if seedSampleData, isNewApp { WorkspaceAppSampleSeeder.seed(manifest: result.manifest, workspacePath: target.primaryPath, appID: result.app.logicalID) }
        setSelectedWorkspaceApp(result.app)
    }

    /// Keeps ⌘F toggling search even though the visible search button lives in
    /// the leading titlebar accessory (`AstraLeadingCommandBar`), which sits
    /// outside the window's key responder chain where a `.keyboardShortcut`
    /// can't fire. The button stays in the SwiftUI hierarchy (so the shortcut
    /// registers) but is made invisible with a zero-size clear label + opacity(0).
    private var searchHotkey: some View {
        Button(action: { isSearchActive.toggle() }) { Color.clear.frame(width: 0, height: 0) }
            .buttonStyle(.plain)
            .keyboardShortcut("f", modifiers: .command)
            .opacity(0)
            .accessibilityHidden(true)
    }

    // F7: ⌘⇧A opens the Workspace App Studio (New App). Hidden hotkey mirroring
    // searchHotkey so it registers without threading a button through the detail
    // view hierarchy; only active when a workspace is selected.
    private var newWorkspaceAppHotkey: some View {
        Button(action: { if effectiveWorkspace != nil, openGlobalPage == nil { startWorkspaceAppStudio() } }) {
            Color.clear.frame(width: 0, height: 0)
        }
        .buttonStyle(.plain)
        .keyboardShortcut("a", modifiers: [.command, .shift])
        .opacity(0)
        .accessibilityHidden(true)
    }

    // Split out of `body` so each modifier chain stays small enough for the
    // SwiftUI type-checker. `body` adds only the .onChange / .sheet tail.
    private var rootLayoutWithChrome: some View {
        rootLayout
        .frame(minHeight: 600)
        .accessibilityIdentifier("MainContentView")
        // Installs the titlebar accessory: leading navigation commands plus the
        // workspace action aligned to the live sidebar edge when it is visible.
        .astraWindowChrome(
            isSearchActive: $isSearchActive,
            sidebarCommands: sidebarTitlebarCommands,
            isSidebarToggleHovered: $isSidebarToggleHovered,
            isSidebarHidden: presentation.isSidebarHidden,
            sidebarWidth: presentation.sidebarWidth,
            showsNewWorkspaceCommand: WorkspaceAvailabilityPresentation(workspaceCount: workspaces.count).showsTitlebarCreationCommand,
            usesWorkspaceShell: usesWorkspaceShell
        )
        .background(searchHotkey)
        .background(newWorkspaceAppHotkey)
        .astraHiddenToolbarBackground()
        // Right-rail toggle. Attached to the NavigationSplitView root so
        // .primaryAction lands at the WINDOW's trailing edge — past the
        // inspector column — instead of at the inspector boundary
        // (where attaching to .detail or to the inspector content put it).
        .toolbar {
            // Sidebar toggle + search live in the leading titlebar accessory
            // (AstraLeadingCommandBar, installed by astraWindowChrome) — pinned
            // beside the traffic lights in every layout. It feeds the hover-to-peek
            // state (isSidebarToggleHovered); the native split-view toggle is
            // suppressed on `sidebarArea` via `.toolbar(removing: .sidebarToggle)`.
            //
            // `.collapsed` hides the sidebar footer (this control's normal home)
            // with no trace at all — restore a fallback for just that state.
            // `.docked`/`.overlay` both already keep the footer on screen.
            if presentation.mode == .collapsed {
                CollapsedSidebarUpdateToolbar(
                    appUpdateController: appUpdateController,
                    onCheckForUpdates: appUpdateController.checkForUpdatesFromButton
                )
            }
            // With workspace navigation the header row holds these, and a window
            // without toolbar items has no toolbar.
            if topRightActions.showsToolbar, !usesWorkspaceShell {
                ToolbarItem(placement: .primaryAction) {
                    topRightToolbar
                }.astraWithoutSharedBackground()
            }
        }
        .modifier(sidebarLayoutObserver)
        .overlay {
            if isSearchActive {
                SearchPanelOverlayContainer(
                    workspaces: workspaces,
                    selectedTask: selectedTaskBinding,
                    selectedWorkspace: selectedWorkspaceBinding,
                    isActive: $isSearchActive
                )
            }
        }
        .overlay(alignment: .topLeading) {
            if !usesWorkspaceShell {
                SidebarPeekContainer(
                    mode: presentation.mode,
                    isTriggerHovered: isSidebarToggleHovered,
                    width: presentation.sidebarWidth,
                    reduceMotion: reduceMotion,
                    onDismiss: { presentation.dismissOverlay() }
                ) {
                    sidebarContent
                }
            }
        }
        .safeAreaInset(edge: .top) {
            // Over the header row they would cover it; there they come under it.
            if !usesWorkspaceShell { topNoticeBanners }
        }
    }

    var topNoticeBanners: some View {
        TopNoticeBannersView(
            recoveryNotice: recoveryNotice,
            updateBlockNotice: updateBlockNotice,
            externalRouteNotice: externalRouteNotice,
            onDismissRecoveryNotice: { recoveryNotice = "" },
            onDismissExternalRouteNotice: { externalRouteNotice = "" },
            onCheckForUpdates: appUpdateController.checkForUpdatesFromButton
        )
    }

    private var topRightToolbar: some View {
        WorkspaceTopRightToolbar(
            actions: topRightActions,
            onToggleBrowser: toggleBrowserCanvas,
            onOpenBrowserEngine: openBrowserCanvas,
            onTogglePlan: toggleWorkspaceCanvas,
            onToggleText: toggleMarkdownCanvas,
            onToggleQuery: toggleQueryCanvas,
            onToggleAppPreview: toggleAppPreviewCanvas,
            onToggleControlPanel: toggleRightRail
        )
    }

    /// The parts of workspace navigation that belong to the whole window.
    private var rootLayoutWithWorkspaceShell: some View {
        rootLayoutWithChrome
            .modifier(WorkspaceShellTitleRemoval(isOn: usesWorkspaceShell))
            .background { workspaceShellHotkeys }
            .environment(\.usesWorkspaceShell, usesWorkspaceShell)
            .environment(\.capabilityAttention, shellCapabilityAttention)
            .environment(\.openCapabilitiesPage, openCapabilitiesPage)
            .environment(\.repeatOpenTask, repeatOpenTask)
            .environment(capabilityDirectory)
            .modifier(CapabilityDirectoryFeed(
                isShown: showsCapabilities, workspaces: workspaces,
                directory: capabilityDirectory, attention: shellCapabilityAttention
            ))
            .onChange(of: usesWorkspaceShell) { applyWorkspaceNavigation() }
    }

    /// Shortcuts of buttons that only today's sidebar and toolbar have.
    @ViewBuilder
    private var workspaceShellHotkeys: some View {
        if usesWorkspaceShell {
            hiddenHotkey("s", modifiers: [.command, .option]) { presentation.toggle() }
            TaskPageKeeper(taskQueue: runtime.taskQueue)
        }
        // All tasks has a New task button of its own, which asks for the workspace.
        if usesWorkspaceShell, openGlobalPage != .allTasks, effectiveWorkspace != nil {
            // It stays taken in an archived workspace, where it does nothing: the
            // File menu would open a new window with it.
            hiddenHotkey("n", modifiers: .command) { startComposingTask() }
        }
    }

    private func hiddenHotkey(
        _ key: KeyEquivalent, modifiers: EventModifiers, action: @escaping () -> Void
    ) -> some View {
        Button(action: action) { Color.clear.frame(width: 0, height: 0) }
            .buttonStyle(.plain)
            .keyboardShortcut(key, modifiers: modifiers)
            .opacity(0)
            .accessibilityHidden(true)
    }

    private var rootLayoutWithFeedbackChrome: some View {
        rootLayoutWithWorkspaceShell
            .focusedSceneValue(\.reportProblemAction, { presentGeneralFeedback(from: .help) })
            .feedbackReportSheetHost(feedbackHostID)
            .modifier(ContentFeedbackAlertsModifier(
                hasCompletedOnboarding: hasCompletedOnboarding,
                offer: $pendingCrashFeedbackOffer,
                errorMessage: $feedbackErrorMessage,
                checkForOffer: checkForCrashFeedbackOffer,
                presentOffer: presentCrashFeedback,
                declineOffer: declineCrashFeedback
            ))
    }

    /// The new-task workspace switcher's hooks and the observers of streamed
    /// writes, in their own layer so `body`'s modifier chain stays within what the
    /// compiler can type-check.
    private var rootLayoutWithNewTaskSwitcher: some View {
        rootLayoutWithFeedbackChrome
            .environment(\.newTaskComposerWorkspaceID, sceneSelection.newTaskComposerWorkspaceID)
            .environment(\.newTaskWorktreeIntents, newTaskWorktreeIntents)
            .environment(\.newTaskWorkspaceSwitcher, NewTaskWorkspaceSwitcher(
                workspaces: workspaces,
                select: { sceneSelection.retargetComposer(to: $0) },
                createWorkspace: { sceneSelection.beginComposerWorkspaceFlow(); createWorkspace() },
                importWorkspace: { sceneSelection.beginComposerWorkspaceFlow(); importWorkspace(); sceneSelection.setComposerWorkspaceFlow(packageImportPresentation.isActive) }
            ))
            .onChange(of: packageImportPresentation.isActive) {
                endComposerWorkspaceFlowUnlessReviewing()
            }
            .background { WorkspaceListLegacySignal(store: workspaceList) }
            .background { SelectedTaskCanvasObserver(task: selectedTask, onChange: handleSelectedTaskCanvasSignatureChanged) }
    }

    /// What follows the open task and the shelf, in its own layer for the compiler.
    private var rootLayoutWithTaskObservers: some View {
        rootLayoutWithNewTaskSwitcher
        .modifier(ScreenTransitionReadinessObserver(coordinator: screenTransitionCoordinator))
        .onChange(of: hasOpenTaskThread) {
            if !usesWorkspaceShell, let activeWorkspaceCanvasItem,
               !canPresentWorkspaceCanvasItem(activeWorkspaceCanvasItem) {
                animatePanelChange {
                    setActiveWorkspaceCanvasItem(nil, intent: .transient)
                }
            }
            // Opening a task while the sidebar is a too-narrow overlay drawer
            // dismisses the drawer so the detail area is visible (no-op when the
            // sidebar is docked or already collapsed).
            if hasOpenTaskThread {
                presentation.handleSelectionCommitted()
            }
        }
        .onChange(of: shelfAvailabilityPolicy) {
            invalidateActiveWorkspaceCanvasItemIfUnavailable(remember: false)
            restorePendingAppPreviewAfterShelfPolicyLoadIfAvailable()
        }
        .task(id: shelfAvailabilityPolicyRefreshSignature) {
            await refreshShelfAvailabilityPolicy()
        }
        .modifier(BrowserSessionPolicyObserver(
            signature: browserSessionPolicyRefreshTriggerSignature,
            onRefresh: refreshBrowserSessionPolicy(source:),
            onTaskEventInserted: handleBrowserPolicyTaskEventInsertion
        ))
        .onChange(of: activeWorkspaceCanvasItem) {
            syncBrowserPresentation()
        }
        // Two workspaces can both show their browser, each with its own page.
        .onChange(of: shelfOwner) { syncBrowserPresentation() }
        .onReceive(currentBrowserSession.$engine) { engine in
            browserToolbarEngine = engine
        }
    }

    /// The sheets and alerts of the window, in their own layer for the compiler.
    private var rootLayoutWithSheets: some View {
        rootLayoutWithTaskObservers
        .sheet(isPresented: $showingConfigure, onDismiss: capabilityEditorClosed) {
            if let ws = effectiveWorkspace {
                ConfigureView(
                    workspace: ws,
                    selectedTab: $configureInitialTab,
                    selectedFocusItemID: $configureFocusItemID,
                    selectedFocusCapabilityPackageID: $configureFocusCapabilityPackageID
                )
            }
        }
        .mcpInstallReviewSheet(
            request: $pendingMCPInstallRequest,
            workspace: effectiveWorkspace,
            onInstalled: openCapabilityPackage
        )
        .sheet(isPresented: $showingWorkspaceEditor) {
            if let ws = effectiveWorkspace {
                WorkspaceDetailView(workspace: ws, onDelete: usesWorkspaceShell ? nil : { deleteWorkspace(ws) })
            }
        }
        .alert("Rename Workspace", isPresented: renameWorkspaceAlertBinding) {
            TextField("Name", text: $renameText)
            Button("Cancel", role: .cancel) { renamingWorkspace = nil }
            Button("Rename") {
                if let ws = renamingWorkspace, !renameText.isEmpty {
                    ws.name = renameText
                    do {
                        try WorkspacePersistenceCoordinator.saveAndAutoExportOrThrow(
                            workspace: ws,
                            modelContext: modelContext
                        )
                    } catch {
                        AppLogger.audit(.workspaceExported, category: "UI", fields: [
                            "operation": "rename_workspace",
                            "error_type": String(describing: type(of: error))
                        ], level: .error)
                    }
                }
                renamingWorkspace = nil
            }
        }
        .sheet(isPresented: $showingSSHEditor) {
            if let ws = effectiveWorkspace {
                SSHConnectionEditorView(
                    connection: SSHConnection(),
                    onSave: { conn in
                        var connections = SSHConnectionManager.load(workspacePath: ws.primaryPath)
                        connections.append(conn)
                        SSHConnectionManager.save(connections, workspacePath: ws.primaryPath)
                        sshReloadTrigger += 1
                        showingSSHEditor = false
                    },
                    onCancel: { showingSSHEditor = false }
                )
            }
        }
        .sheet(item: $editingSSHConnection) { conn in
            if let ws = effectiveWorkspace {
                SSHConnectionEditorView(
                    connection: conn,
                    onSave: { updated in
                        var connections = SSHConnectionManager.load(workspacePath: ws.primaryPath)
                        if let idx = connections.firstIndex(where: { $0.id == updated.id }) {
                            connections[idx] = updated
                        }
                        SSHConnectionManager.save(connections, workspacePath: ws.primaryPath)
                        sshReloadTrigger += 1
                        editingSSHConnection = nil
                    },
                    onCancel: { editingSSHConnection = nil }
                )
            }
        }
        .sheet(isPresented: $showingNewSchedule) {
            if let ws = effectiveWorkspace {
                // A sheet is outside the page that says so to its views.
                ScheduleEditorView(workspace: ws)
                    .environment(\.isWorkspaceArchived, WorkspaceArchiveScope.isArchived(ws))
            }
        }
        .sheet(item: $packageImportPresentation.presented, onDismiss: { packageImportPresentation.sheetDismissed() }) { request in
            WorkspacePackageImportReviewView(packageURL: request.url) { imported in
                let inComposerFlow = sceneSelection.isInComposerWorkspaceFlow
                packageImportPresentation.presented = nil
                if let imported {
                    applyWorkspaceSelectionUpdate(workspaceSelectionCoordinator.importWorkspace(imported))
                }
                // Later packages in the same selection keep the composer too.
                if inComposerFlow, packageImportPresentation.isActive { sceneSelection.beginComposerWorkspaceFlow() }
            }
            .id(request.id)
        }
        .sheet(item: $editingSchedule) { schedule in
            if let ws = schedule.workspace ?? effectiveWorkspace {
                ScheduleEditorView(workspace: ws, schedule: schedule)
                    .environment(\.isWorkspaceArchived, WorkspaceArchiveScope.isArchived(ws))
            }
        }
        .sheet(isPresented: $showingNewWorkspace, onDismiss: resetNewWorkspaceDraft) {
            NewWorkspaceSheet(
                draft: $newWorkspaceDraft,
                rootPath: resolvedRoot,
                tileNeighbors: usesWorkspaceShell ? workspaces : nil,
                onCancel: {
                    resetNewWorkspaceDraft()
                    showingNewWorkspace = false
                },
                onCreate: finalizeNewWorkspace
            )
            .workspaceCredentialRecoveryAlert($workspaceCapabilityNotice, retry: finalizeNewWorkspace)
        }
        .workspaceCapabilityEnableFailureAlert($workspaceCapabilityNotice)
        .taskDeletionFailureAlert($taskDeletionFailure)
        .workspaceDeletionFailureAlert($workspaceDeletionFailure)
        .modifier(WorkspaceArchivePresentation(model: workspaceArchive))
        .modifier(WorkspaceTilePresentation(workspace: $tileWorkspace, others: workspaces))
        .alert(item: $linkedScheduleWarning) { warning in
            Alert(
                title: Text(warning.action.alertTitle),
                message: Text(warning.message),
                primaryButton: .destructive(Text(warning.action.confirmLabel)) {
                    pauseSchedulesAndContinue(warning)
                },
                secondaryButton: .cancel()
            )
        }
    }

    /// What starts, stops and follows the window, in its own layer for the compiler.
    private var rootLayoutWithLifecycle: some View {
        rootLayoutWithSheets
        .id(uiScale)
        .onAppear {
            applyWorkspaceNavigation()
            workspaceArchive.connect(workspaceArchiveActions)
            sidebarTitlebarCommands.installSidebarToggleHandler(handleSidebarToggle)
            sidebarTitlebarCommands.installNewWorkspaceHandler(createWorkspace)
            handleAppear()
        }
        .onDisappear {
            workspaceArchive.disconnect()
            sidebarTitlebarCommands.clearSidebarToggleHandler()
            sidebarTitlebarCommands.clearNewWorkspaceHandler()
            TaskOpenResponsivenessTelemetry.cancel(scope: taskOpenResponsivenessScope, reason: "content_view_disappeared")
            screenTransitionCoordinator.cancelForViewDisappearance()
            browserSessionPolicyRefreshTask?.cancel()
        }
        .onChange(of: executionSettingsSignature) { applySettings() }
        .background {
            UpdateSafetyObserver(
                taskQueue: runtime.taskQueue,
                runningTaskCount: runningTaskCount,
                onChange: handleUpdateSafetyChange
            )
        }
        .onChange(of: workspaceSelectionSignature) {
            handleWorkspaceSelectionSignatureChanged()
        }
        .onChange(of: pendingExternalRouteID) {
            handlePendingExternalRoute()
        }
        .onChange(of: selectedWorkspace) {
            handleSelectedWorkspaceChanged()
        }
        .onChange(of: selectedTaskUnreadSignature) {
            markSelectedTaskReadIfNeeded()
        }
        .background { if usesWorkspaceShell { WorkspaceWindowCloseQuestion(documents: markdownSessionStore, pages: workspacePages) } }
    }

    /// Nil with today's sidebar: it never asked about unsaved text.
    private var documentsThatAskBeforeClosing: ShelfMarkdownSessionStore? {
        guard usesWorkspaceShell else { return nil }
        return markdownSessionStore
    }

    var body: some View {
        rootLayoutWithLifecycle
        .environment(\.workspaceDocumentStore, documentsThatAskBeforeClosing)
        .environment(\.preflightCache, runtime.preflightCache)
        // Publish window-scoped actions so File menu commands (New /
        // Import Workspace) can invoke them. See ASTRAApp.swift
        // for the matching FocusedValueKey definitions.
        .focusedSceneValue(\.newWorkspaceAction, { createWorkspace() })
        .focusedSceneValue(\.importWorkspaceAction, { importWorkspace() })
        .sheet(isPresented: onboardingSheetBinding) {
            OnboardingWizardView(
                hasCompletedOnboarding: onboardingCompletionBinding,
                allowsDismiss: onboardingReplayRequested,
                onDismiss: { onboardingCompletionBinding.wrappedValue = true },
                onCreateWorkspace: finalizeOnboardingWorkspace
            )
            .environment(\.preflightCache, runtime.preflightCache)
            .interactiveDismissDisabled(!onboardingReplayRequested)
        }
    }

    // MARK: - View State

    private var updateBlockNotice: String? {
        if case .blocked(let message) = appUpdateController.status {
            return message
        }
        return nil
    }

    // MARK: - UI Actions

    private func handleUpdateSafetyChange() {
        refreshRunningTaskCount()
        refreshUpdateSafetyHooks()
    }

    func openCapabilitiesManager() {
        openConfigureTab(.capabilities, itemID: nil)
    }

    private func openSkillsManager() {
        configureInitialTab = .skills
        configureFocusItemID = nil
        configureFocusCapabilityPackageID = nil
        showingConfigure = true
    }

    func openConfigureTab(_ tab: ConfigureTab, itemID: UUID?) {
        configureInitialTab = tab
        configureFocusItemID = itemID
        configureFocusCapabilityPackageID = nil
        showingConfigure = true
    }

    private func openCapabilityPackage(_ packageID: String) {
        configureInitialTab = .capabilities
        configureFocusItemID = nil
        configureFocusCapabilityPackageID = packageID
        showingConfigure = true
    }

    private func showWorkspaceEditor() {
        showingWorkspaceEditor = true
    }

    private func beginEditingWorkspace(_ workspace: Workspace) {
        applySceneSelectionIntent {
            sceneSelection.openWorkspace(workspace)
        }
        showingWorkspaceEditor = true
    }

    private func beginRenamingWorkspace(_ workspace: Workspace) {
        renameText = workspace.name
        renamingWorkspace = workspace
    }

    private func showNewSchedule() {
        guard !startsNothing(in: effectiveWorkspace) else { return }
        guard !usesWorkspaceShell else { return openNewRoutine() }
        showingNewSchedule = ScheduleCreationGate.canPresent(effectiveWorkspace: effectiveWorkspace)
    }

    func beginEditingSchedule(_ schedule: TaskSchedule) {
        guard !usesWorkspaceShell else { return openRoutine(schedule) }
        editingSchedule = schedule
    }

    private func showSSHConnectionEditor() {
        showingSSHEditor = true
    }

    func beginEditingSSHConnection(_ connection: SSHConnection) {
        editingSSHConnection = connection
    }

    private func animatePanelChange(_ changes: () -> Void) {
        withAnimation(panelTransitionAnimation) {
            changes()
        }
    }

    private func handleSidebarToggle() {
        guard presentation.shouldClearRightSidePanelBeforeReveal else {
            presentation.toggle()
            return
        }

        beginRightRailTransition(isPresenting: false, source: "sidebar_reveal")
        animatePanelChange {
            setActiveWorkspaceCanvasItem(nil, intent: .explicitUserChoice)
            rightPanel.dismissRail()
            presentation.revealAfterClearingRightSidePanel()
        }
        screenTransitionCoordinator.stateCommitted()
    }

    private func handleSelectedTaskCanvasSignatureChanged() {
        cachedHasCanvasContent = selectedTask.flatMap { TaskPlanService.reconstruct(for: $0).plan } != nil
        if !usesWorkspaceShell, let activeWorkspaceCanvasItem,
           !canPresentWorkspaceCanvasItem(activeWorkspaceCanvasItem) {
            setActiveWorkspaceCanvasItem(nil, intent: .transient)
        }
        refreshMarkdownShelfAvailabilityForSelectedTask()
        refreshQueryShelfAvailabilityForSelectedTask()
        refreshGeneratedHTMLAvailabilityForSelectedTask()
        restoreRememberedWorkspaceCanvasItemIfAvailable()
    }

    private var workspaceCanvasPreferenceService: WorkspaceCanvasItemPreferenceService { WorkspaceCanvasItemPreferenceService(modelContext: modelContext) }

    private var taskReadStateService: TaskReadStateService { TaskReadStateService(modelContext: modelContext) }

    private func setRightRailPresented(_ isPresented: Bool) {
        if usesWorkspaceShell { return setTaskDetailsPresented(isPresented) }
        beginRightRailTransition(isPresenting: isPresented, source: "rail_toggle")
        animatePanelChange { rightPanel.setRailPresented(isPresented) }
        if isPresented {
            workspaceCanvasPreferenceService.apply(.explicitUserChoice, item: nil, for: selectedTask)
        }
        screenTransitionCoordinator.stateCommitted()
    }

    private func presentRightRail(rememberShelfState: Bool = true) {
        // The details of a task open and close only with their own button, and
        // stay from task to task as the person left them.
        guard !usesWorkspaceShell else { return }
        beginRightRailTransition(isPresenting: true, source: "rail_toggle")
        animatePanelChange {
            rightPanel.presentRail()
        }
        if rememberShelfState {
            workspaceCanvasPreferenceService.apply(.explicitUserChoice, item: nil, for: selectedTask)
        }
        screenTransitionCoordinator.stateCommitted()
    }

    func presentCanvas(_ item: WorkspaceCanvasItem) {
        guard canPresentWorkspaceCanvasItem(item) else { return }
        beginScreenTransitionIfNeeded(to: item, source: "shelf_action")
        commitWorkspaceCanvasItemChange {
            rightPanel.presentCanvas(item, in: shelfOwner, newPage: emptyShelfPage)
        }
        // With tabs the shelf belongs to the workspace, and no task remembers it.
        if !usesWorkspaceShell {
            workspaceCanvasPreferenceService.apply(.explicitUserChoice, item: item, for: selectedTask)
        }
        screenTransitionCoordinator.stateCommitted()
    }

    private var workspaceCanvasItemBinding: Binding<WorkspaceCanvasItem?> {
        Binding(
            get: { activeWorkspaceCanvasItem },
            set: { item in
                guard item.map(canPresentWorkspaceCanvasItem) ?? true else { return }
                setActiveWorkspaceCanvasItem(item, intent: .explicitUserChoice)
            }
        )
    }

    func setActiveWorkspaceCanvasItem(_ item: WorkspaceCanvasItem?, intent: WorkspaceCanvasPreferenceIntent, hidesRail: Bool = false) {
        if usesWorkspaceShell { return setShelfItem(item, intent: intent) }
        beginScreenTransitionIfNeeded(to: item, source: "shelf_state", hidesRail: hidesRail)
        commitWorkspaceCanvasItemChange {
            if hidesRail { rightPanel.hideRailWithoutClearingCanvasItem() }
            rightPanel.setActiveCanvasItem(item)
        }
        workspaceCanvasPreferenceService.apply(intent, item: item, for: selectedTask)
        screenTransitionCoordinator.stateCommitted()
    }

    /// Canvas shelves are docked beside the transcript. Committing the final
    /// geometry in one transaction prevents an enclosing `withAnimation` from
    /// interpolating transcript width and re-laying out long Markdown chats on
    /// every frame.
    func commitWorkspaceCanvasItemChange(_ changes: () -> Void) {
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction, changes)
    }

    private func restoreRememberedWorkspaceCanvasItemIfAvailable() {
        guard let item = rightPanel.restoreRememberedItemIfAvailable(
            rememberedItem: workspaceCanvasPreferenceService.rememberedItem(for: selectedTask),
            canPresent: canPresentWorkspaceCanvasItem,
            willRestore: { item in
                beginScreenTransition(destination: screenTransitionDestination(item), source: "remembered_shelf_restore",
                    panels: .init(previous: currentRightPanelName, next: "shelf_\(item.rawValue)"))
            }
        ) else {
            return
        }

        screenTransitionCoordinator.stateCommitted()
        prepareWorkspaceCanvasItemForPresentation(item, source: "remembered_shelf_restore")
    }

    private func invalidateActiveWorkspaceCanvasItemIfUnavailable(remember: Bool) {
        if usesWorkspaceShell { return dropDisabledShelfTabs() }
        let nextItem = WorkspaceCanvasPolicyTransition.itemAfterPolicyChange(
            currentItem: activeWorkspaceCanvasItem,
            policy: shelfAvailabilityPolicy,
            context: shelfAvailabilityContext
        )
        guard nextItem != activeWorkspaceCanvasItem else { return }
        setActiveWorkspaceCanvasItem(nextItem, intent: remember ? .explicitUserChoice : .transient)
    }

    private func restorePendingAppPreviewAfterShelfPolicyLoadIfAvailable() {
        guard pendingAppPreviewPolicyRestore else { return }
        if usesWorkspaceShell {
            // Another tab can be open, and the preview comes beside it.
            guard isComposingWorkspaceApp else { return pendingAppPreviewPolicyRestore = false }
            guard canPresentWorkspaceCanvasItem(.appPreview) else { return }
            pendingAppPreviewPolicyRestore = false
            return setActiveWorkspaceCanvasItem(.appPreview, intent: .transient)
        }
        let nextItem = WorkspaceCanvasPolicyTransition.itemAfterPendingAppPreviewPolicyRestore(
            currentItem: activeWorkspaceCanvasItem,
            pendingRestore: true,
            policy: shelfAvailabilityPolicy,
            context: shelfAvailabilityContext
        )
        if nextItem != activeWorkspaceCanvasItem {
            pendingAppPreviewPolicyRestore = false
            setActiveWorkspaceCanvasItem(nextItem, intent: .transient)
            return
        }
        if !isComposingWorkspaceApp { pendingAppPreviewPolicyRestore = false }
    }

    func canPresentWorkspaceCanvasItem(_ item: WorkspaceCanvasItem) -> Bool {
        guard openGlobalPage == nil else { return false }
        return shelfAvailabilityPolicy.canPresent(item.shelfID, in: shelfAvailabilityContext)
    }

    private func prepareWorkspaceCanvasItemForPresentation(_ item: WorkspaceCanvasItem, source: String) {
        switch item {
        case .plan:
            return
        case .markdown:
            let session = currentMarkdownSession
            session.bindToTask(selectedTask?.id, ownerID: selectedTask?.persistentModelID)
            guard !selectedTaskPreferredMarkdownPath.isEmpty else { return }
            let url = URL(fileURLWithPath: selectedTaskPreferredMarkdownPath)
            let request = session.prepareLoad(url, automatically: true)
            Task { await session.load(request) }
        case .browser:
            currentBrowserSession.bindToTask(selectedTask?.id, ownerID: selectedTask?.persistentModelID)
            loadPreferredGeneratedHTMLForBrowserShelfIfNeeded(source: source)
        case .query:
            querySession.bindToTask(selectedTask?.id)
            guard !selectedTaskPreferredQueryPath.isEmpty else { return }
            let url = URL(fileURLWithPath: selectedTaskPreferredQueryPath)
            if querySession.selectedDocument?.sourcePath != url.path {
                querySession.loadFile(url)
            }
        case .appPreview:
            // The studio session is already bound when the Studio opens — nothing to prepare.
            return
        }
    }

    private func toggleRightRail() {
        if activeWorkspaceCanvasItem != nil || !isWorkspaceRightRailVisible {
            presentRightRail()
        } else {
            setRightRailPresented(false)
        }
    }

    private func toggleWorkspaceCanvas() {
        guard canPresentWorkspaceCanvasItem(.plan) else {
            animatePanelChange {
                if activeWorkspaceCanvasItem == .plan {
                    setActiveWorkspaceCanvasItem(nil, intent: .explicitUserChoice)
                }
            }
            return
        }
        if activeWorkspaceCanvasItem == .plan {
            animatePanelChange {
                setActiveWorkspaceCanvasItem(nil, intent: .explicitUserChoice)
            }
        } else {
            presentCanvas(.plan)
        }
    }

    private func toggleBrowserCanvas() {
        if activeWorkspaceCanvasItem == .browser {
            animatePanelChange {
                setActiveWorkspaceCanvasItem(nil, intent: .explicitUserChoice)
            }
        } else {
            guard canPresentWorkspaceCanvasItem(.browser) else { return }
            if usesWorkspaceShell { return presentCanvas(.browser) }
            currentBrowserSession.bindToTask(selectedTask?.id, ownerID: selectedTask?.persistentModelID)
            loadPreferredGeneratedHTMLForBrowserShelfIfNeeded(source: "browser_shelf_open")
            presentCanvas(.browser)
        }
    }

    private func openBrowserCanvas(engine: ShelfBrowserEngine) {
        guard canPresentWorkspaceCanvasItem(.browser) else { return }
        if usesWorkspaceShell { return openShelfBrowser(engine: engine) }
        let session = currentBrowserSession
        session.bindToTask(selectedTask?.id, ownerID: selectedTask?.persistentModelID)
        if session.engine != engine {
            session.engine = engine
        }
        browserToolbarEngine = engine
        loadPreferredGeneratedHTMLForBrowserShelfIfNeeded(source: "browser_shelf_open")
        if activeWorkspaceCanvasItem != .browser {
            presentCanvas(.browser)
        }
    }

    private func toggleMarkdownCanvas() {
        guard canPresentWorkspaceCanvasItem(.markdown) else {
            if activeWorkspaceCanvasItem == .markdown {
                animatePanelChange {
                    setActiveWorkspaceCanvasItem(nil, intent: .explicitUserChoice)
                }
            }
            return
        }
        let session = currentMarkdownSession
        session.bindToTask(selectedTask?.id, ownerID: selectedTask?.persistentModelID)
        if !selectedTaskPreferredMarkdownPath.isEmpty {
            let url = URL(fileURLWithPath: selectedTaskPreferredMarkdownPath)
            let request = session.prepareLoad(url, automatically: true)
            Task { await session.load(request) }
        }
        if activeWorkspaceCanvasItem == .markdown {
            animatePanelChange {
                setActiveWorkspaceCanvasItem(nil, intent: .explicitUserChoice)
            }
        } else {
            presentCanvas(.markdown)
        }
    }

    private func toggleQueryCanvas() {
        guard canPresentWorkspaceCanvasItem(.query) else {
            if activeWorkspaceCanvasItem == .query {
                animatePanelChange {
                    setActiveWorkspaceCanvasItem(nil, intent: .explicitUserChoice)
                }
            }
            return
        }
        querySession.bindToTask(selectedTask?.id)
        if !selectedTaskPreferredQueryPath.isEmpty {
            let url = URL(fileURLWithPath: selectedTaskPreferredQueryPath)
            if querySession.selectedDocument?.sourcePath != url.path {
                querySession.loadFile(url)
            }
        }
        if activeWorkspaceCanvasItem == .query {
            animatePanelChange {
                setActiveWorkspaceCanvasItem(nil, intent: .explicitUserChoice)
            }
        } else {
            presentCanvas(.query)
        }
    }

    private func refreshMarkdownShelfAvailabilityForSelectedTask() {
        markdownAvailabilityTask?.cancel()
        guard let selectedTask else {
            _ = markdownContentOwner.startsOver(for: nil, hasFolder: false)
            selectedTaskHasMarkdownShelfContent = false
            selectedTaskPreferredMarkdownPath = ""
            return
        }

        let ownerID = selectedTask.persistentModelID
        let attachedMarkdownPath = preferredAttachedMarkdownPath(for: selectedTask)
        let taskFolder = TaskWorkspaceAccess(task: selectedTask).taskFolder
        if markdownContentOwner.startsOver(for: ownerID, hasFolder: !taskFolder.isEmpty) || !selectedTaskHasMarkdownShelfContent {
            selectedTaskPreferredMarkdownPath = attachedMarkdownPath ?? ""
            selectedTaskHasMarkdownShelfContent = attachedMarkdownPath != nil
        }
        guard !taskFolder.isEmpty else {
            closeMarkdownShelfIfUnavailable()
            return
        }

        markdownAvailabilityTask = Task {
            let generatedMarkdownPath = await TaskGeneratedFiles.preferredFileAsync(.markdown, in: taskFolder)

            await MainActor.run {
                guard !Task.isCancelled,
                      self.selectedTask?.persistentModelID == ownerID else {
                    return
                }

                if let generatedMarkdownPath {
                    selectedTaskPreferredMarkdownPath = generatedMarkdownPath
                    selectedTaskHasMarkdownShelfContent = true
                } else if let attachedMarkdownPath {
                    selectedTaskPreferredMarkdownPath = attachedMarkdownPath
                    selectedTaskHasMarkdownShelfContent = true
                } else {
                    selectedTaskPreferredMarkdownPath = ""
                    selectedTaskHasMarkdownShelfContent = false
                    closeMarkdownShelfIfUnavailable()
                }
                restoreRememberedWorkspaceCanvasItemIfAvailable()
            }
        }
    }

    private func preferredAttachedMarkdownPath(for task: AgentTask) -> String? {
        let paths = TaskGeneratedFiles.markdownFiles(inInputs: task.inputs)
        return TaskGeneratedFiles.preferredMarkdownFile(in: paths)
    }

    private func refreshQueryShelfAvailabilityForSelectedTask() {
        queryAvailabilityTask?.cancel()
        guard let selectedTask else {
            _ = queryContentOwner.startsOver(for: nil, hasFolder: false)
            selectedTaskHasQueryShelfContent = false
            selectedTaskPreferredQueryPath = ""
            closeQueryShelfIfUnavailable()
            return
        }

        let taskID = selectedTask.id
        let attachedSQLPath = preferredAttachedSQLPath(for: selectedTask)
        let hasQueryIntent = taskHasQueryIntent(selectedTask)
        let taskFolder = TaskWorkspaceAccess(task: selectedTask).taskFolder
        if queryContentOwner.startsOver(for: selectedTask.persistentModelID, hasFolder: !taskFolder.isEmpty) || !selectedTaskHasQueryShelfContent {
            selectedTaskPreferredQueryPath = attachedSQLPath ?? ""
            selectedTaskHasQueryShelfContent = attachedSQLPath != nil || hasQueryIntent
        }
        guard !taskFolder.isEmpty else {
            closeQueryShelfIfUnavailable()
            showQueryOfSelectedTask()
            return
        }

        queryAvailabilityTask = Task {
            let generatedSQLPath = await TaskGeneratedFiles.preferredFileAsync(.sql, in: taskFolder)

            await MainActor.run {
                guard !Task.isCancelled,
                      self.selectedTask?.id == taskID else {
                    return
                }

                if let generatedSQLPath {
                    selectedTaskPreferredQueryPath = generatedSQLPath
                    selectedTaskHasQueryShelfContent = true
                } else if let attachedSQLPath {
                    selectedTaskPreferredQueryPath = attachedSQLPath
                    selectedTaskHasQueryShelfContent = true
                } else if hasQueryIntent {
                    selectedTaskPreferredQueryPath = ""
                    selectedTaskHasQueryShelfContent = true
                } else {
                    selectedTaskPreferredQueryPath = ""
                    selectedTaskHasQueryShelfContent = false
                    closeQueryShelfIfUnavailable()
                }
                showQueryOfSelectedTask()
                restoreRememberedWorkspaceCanvasItemIfAvailable()
            }
        }
    }

    private func preferredAttachedSQLPath(for task: AgentTask) -> String? {
        let paths = TaskGeneratedFiles.sqlFiles(inInputs: task.inputs)
        return TaskGeneratedFiles.preferredSQLFile(in: paths)
    }

    private func taskHasQueryIntent(_ task: AgentTask) -> Bool {
        let normalized = normalizedQueryIntentText([
            task.title,
            task.goal,
            task.inputs.joined(separator: " "),
            task.constraints.joined(separator: " "),
            task.acceptanceCriteria.joined(separator: " ")
        ].joined(separator: " "))
        guard !normalized.isEmpty else { return false }

        let tokens = Set(normalized.split(separator: " ").map(String.init))
        let strongQueryTerms: Set<String> = [
            "sql", "bigquery", "bq", "query", "queries",
            "database", "databases", "dataset", "datasets",
            "schema", "schemas", "omop", "cohort"
        ]
        if !tokens.isDisjoint(with: strongQueryTerms) {
            return true
        }

        guard workspaceHasQueryCapability(task.workspace) else { return false }

        let queryVerbs: Set<String> = [
            "count", "list", "check", "inspect", "find", "show",
            "get", "read", "validate", "verify", "summarize"
        ]
        let dataNouns: Set<String> = [
            "table", "tables", "row", "rows", "column", "columns",
            "patient", "patients", "person", "mrn", "record", "records"
        ]
        return !tokens.isDisjoint(with: queryVerbs) && !tokens.isDisjoint(with: dataNouns)
    }

    private func normalizedQueryIntentText(_ text: String) -> String {
        text
            .lowercased()
            .replacingOccurrences(of: #"[^a-z0-9]+"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func workspaceHasQueryCapability(_ workspace: Workspace?) -> Bool {
        guard let workspace else { return false }
        let hasCloudCommands: Bool = workspace.enabledCapabilityIDs.contains("gcloud-workflow")
            && workspace.installedPluginIDSet.contains("gcloud-workflow")
        return hasCloudCommands
            || ConnectionSwitch.onAccounts(in: workspace).contains { connector in
                let serviceType = connector.serviceType.lowercased()
                return serviceType == "gcloud" || serviceType == "bigquery" || serviceType == "database"
            }
            || workspace.localTools.contains { tool in
                tool.command == "bq" || tool.displayCommand.contains("bq ")
            }
    }

    private func closeMarkdownShelfIfUnavailable() {
        guard !usesWorkspaceShell, activeWorkspaceCanvasItem == .markdown, effectiveWorkspace == nil else { return }
        animatePanelChange {
            setActiveWorkspaceCanvasItem(nil, intent: .transient)
        }
    }

    private func closeQueryShelfIfUnavailable() {
        guard !usesWorkspaceShell, activeWorkspaceCanvasItem == .query, !selectedTaskHasQueryShelfContent else { return }
        animatePanelChange {
            setActiveWorkspaceCanvasItem(nil, intent: .transient)
        }
    }

    private func clearGeneratedHTMLDiscoveryState() {
        selectedTaskPreferredHTMLPath = GeneratedHTMLDiscoveryState.empty.preferredPath
        lastGeneratedHTMLDiscoverySignature = GeneratedHTMLDiscoveryState.empty.signature
    }

    private func refreshGeneratedHTMLAvailabilityForSelectedTask() {
        guard isBrowserPinnedToTask else { return }
        guard let selectedTask else {
            generatedHTMLDiscoveryTask?.cancel()
            clearGeneratedHTMLDiscoveryState()
            return
        }

        let taskID = selectedTask.id
        let ownerID = selectedTask.persistentModelID
        let taskFolder = TaskWorkspaceAccess(task: selectedTask).taskFolder
        guard !taskFolder.isEmpty else {
            generatedHTMLDiscoveryTask?.cancel()
            clearGeneratedHTMLDiscoveryState()
            return
        }

        generatedHTMLDiscoveryTask?.cancel()
        generatedHTMLDiscoveryTask = Task {
            let preferredPath = await TaskGeneratedFiles.preferredFileAsync(.html, in: taskFolder)
            guard !Task.isCancelled, let path = preferredPath else {
                await MainActor.run {
                    guard !Task.isCancelled,
                          self.selectedTask?.persistentModelID == ownerID else {
                        return
                    }
                    clearGeneratedHTMLDiscoveryState()
                }
                return
            }

            let discoveryState = GeneratedHTMLDiscoveryState.discovered(preferredPath: path, taskID: taskID)
            await MainActor.run {
                // Compare against the signature already computed off-main above
                // rather than calling shouldApplyDiscovery(), which would re-run
                // an attributesOfItem stat on the main actor for the same path.
                // See the UI responsiveness audit (Cluster 2).
                guard !Task.isCancelled,
                      self.selectedTask?.persistentModelID == ownerID,
                      lastGeneratedHTMLDiscoverySignature != discoveryState.signature else {
                    return
                }

                selectedTaskPreferredHTMLPath = discoveryState.preferredPath
                lastGeneratedHTMLDiscoverySignature = discoveryState.signature
                logGeneratedHTMLDiscovery(
                    taskID: taskID,
                    event: "artifact_discovered",
                    reason: "explicit_open_required",
                    targetPath: discoveryState.preferredPath
                )
                restoreRememberedWorkspaceCanvasItemIfAvailable()
            }
        }
    }

    /// With workspace navigation the outputs of a task open pages of their own.
    func loadPreferredGeneratedHTMLForBrowserShelfIfNeeded(source: String) {
        guard !usesWorkspaceShell, !selectedTaskPreferredHTMLPath.isEmpty else { return }

        let taskID = selectedTask?.id
        let policy = currentBrowserSessionPolicy
        let session = browserSessionStore.session(
            for: taskID,
            pinnedToTask: isBrowserPinnedToTask,
            enabledBrowserAdapters: policy.enabledBrowserAdapters,
            githubReadOnlyMode: policy.githubReadOnlyMode,
            taskOwnerID: selectedTask?.persistentModelID,
            workspace: shelfOwner
        )
        guard TaskGeneratedFiles.shouldLoadGeneratedHTMLOnUserOpen(
            currentBrowserURL: session.currentURL,
            targetPath: selectedTaskPreferredHTMLPath
        ) else {
            return
        }

        session.load(URL(fileURLWithPath: selectedTaskPreferredHTMLPath), source: source)
        if let taskID {
            let discoveryState = GeneratedHTMLDiscoveryState.discovered(
                preferredPath: selectedTaskPreferredHTMLPath,
                taskID: taskID
            )
            selectedTaskPreferredHTMLPath = discoveryState.preferredPath
            lastGeneratedHTMLDiscoverySignature = discoveryState.signature
        }
        syncBrowserPresentation()
    }
    private func logGeneratedHTMLDiscovery(
        taskID: UUID,
        event: String,
        reason: String,
        targetPath: String
    ) {
        var fields = ShelfBrowserURLLogFields.fields(for: URL(fileURLWithPath: targetPath), prefix: "target")
        fields["event"] = event
        fields["reason"] = reason
        fields["pinned_to_task"] = String(isBrowserPinnedToTask)
        AppLogger.audit(.shelfBrowserPreview, category: "Browser", taskID: taskID, fields: fields)
    }
    @MainActor
    private func refreshShelfAvailabilityPolicy() async {
        let signature = shelfAvailabilityPolicyRefreshSignature
        let workspace = effectiveWorkspace
        let hasEnabledPacks = shelfAvailabilityPolicyWorkspaceHasEnabledPacks
        let catalogSnapshot = hasEnabledPacks
            ? await Task.detached { AstraPackCatalog().load() }.value
            : nil
        guard !Task.isCancelled, signature == shelfAvailabilityPolicyRefreshSignature else { return }
        cachedShelfAvailabilityPolicy = AstraPackWorkspaceProfileProvider.shelfAvailabilityPolicy(
            for: workspace,
            catalogSnapshot: catalogSnapshot
        )
        cachedShelfAvailabilityPolicySignature = signature
    }
    private func refreshBrowserSessionPolicy(source: String) {
        browserSessionPolicyRefreshTask?.cancel()
        let startedAt = DispatchTime.now().uptimeNanoseconds
        let token = browserSessionPolicyRefreshGate.begin(), task = selectedTask; syncBrowserPresentation()
        let taskID = task?.id, workspace = task?.workspace ?? effectiveWorkspace
        let taskOwnerID = task?.persistentModelID, workspaceOwnerID = workspace?.persistentModelID
        let workspaceID = workspace?.id, enabledCapabilityIDs = normalizedEnabledCapabilityIDs(for: task)
        let taskEventRevision = browserSessionPolicyTaskProjection.revision(for: task)
        let latestUserMessage = browserSessionPolicyTaskProjection.latestUserMessage(for: task, modelContext: modelContext)
        let contextSnapshot = task.map { BrowserSessionPolicyContext.Snapshot(
            goal: $0.goal, latestUserMessage: latestUserMessage) }
        let contextText = contextSnapshot.map(BrowserSessionPolicyContext.latestContextText(in:)) ?? ""
        let hostControlInput = task.map { BrowserSessionPolicyContext.HostControlInput(task: $0,
            enabledPackageIDs: enabledCapabilityIDs, contextText: contextText) }
        let isDraft = task?.status == .draft
        let hasRuns = isDraft && task.map { BrowserSessionPolicyContext.hasRuns(task: $0, modelContext: modelContext) } == true
        let environmentSnapshot = DockerExecutionPlanner.EnvironmentSnapshot(taskSnapshotJSON: task?.executionEnvironmentSnapshotJSON,
            workspaceEnvironmentJSON: isDraft && !hasRuns ? workspace?.activeExecutionEnvironmentJSON : nil, isDraft: isDraft, hasRuns: hasRuns)
        let catalogPolicyInput = workspace.map(BrowserSessionPolicyContext.CatalogPolicyInput.init(workspace:))
        browserSessionPolicyRefreshTask = Task { @MainActor in
            let diskSnapshot = await Task.detached(priority: .userInitiated) {
                let packages = CapabilityRuntimeResourceMatcher.packageDefinitions()
                return (
                    approvalRevision: CapabilityApprovalStore().revisionFingerprint(),
                    packageFingerprint: CapabilityRuntimeResourceMatcher.packageDefinitionsFingerprint(),
                    packages: packages,
                    approvals: CapabilityApprovalStore().records(),
                    contextText: contextText, environment: DockerExecutionPlanner.resolveEnvironment(from: environmentSnapshot),
                    policyContext: catalogPolicyInput?.resolve(),
                    hostControlCapabilitySnapshot: hostControlInput?.resolve(packageDefinitions: packages))
            }.value
            guard !Task.isCancelled, selectedTask?.persistentModelID == taskOwnerID,
                  (selectedTask?.workspace ?? effectiveWorkspace)?.persistentModelID == workspaceOwnerID else { return }
            let environmentRevision = diskSnapshot.environment.signatureFingerprint
            let signature = BrowserSessionPolicySignature(
                taskID: taskID, workspaceID: workspaceID, taskOwnerID: taskOwnerID, workspaceOwnerID: workspaceOwnerID,
                environmentRevision: environmentRevision,
                enabledCapabilityIDs: enabledCapabilityIDs, approvalRevision: diskSnapshot.approvalRevision,
                packageDefinitionFingerprint: diskSnapshot.packageFingerprint, taskEventRevision: taskEventRevision,
                catalogPolicyRevision: catalogPolicyInput?.signature ?? "no-policy")
            let policy = browserSessionPolicyCache.policy(
                for: signature,
                source: BrowserSessionPolicySource(
                    packageDefinitions: { diskSnapshot.packages },
                    approvalRecords: { diskSnapshot.approvals },
                    latestContextText: { diskSnapshot.contextText },
                    environment: { diskSnapshot.environment },
                    enabledBrowserAdapters: { signature, packages, approvalRecords in
                        guard var policyContext = diskSnapshot.policyContext else { return [] }
                        policyContext.approvalRecords = approvalRecords
                        return packages.filter {
                            signature.enabledCapabilityIDs.contains($0.id)
                                && CapabilityCatalogPolicy.decision(for: $0, context: policyContext).canRun
                        }
                            .flatMap(\.browserAdapters)
                            .compactMap(BrowserSiteAdapterID.normalized)
                    },
                    githubReadOnlyMode: { environment, _ in BrowserSessionPolicyContext.githubReadOnlyMode(
                        environment: environment, capabilitySnapshot: diskSnapshot.hostControlCapabilitySnapshot) }
                )
            )
            guard browserSessionPolicyRefreshGate.accept(policy, for: token) else { return }
            syncBrowserPresentation()
            // Most of these fires are no-ops; `BrowserSessionPolicyRefreshAudit`
            // owns why that is and what it costs to say so.
            // Read against this refresh's own identity, so a policy left over
            // from the task the user just switched away from is treated as no
            // previous policy at all rather than as agreement.
            let audit = BrowserSessionPolicyRefreshAudit(
                source: source,
                previous: lastPublishedBrowserSessionPolicy?.policyForSession(
                    taskID: signature.taskID,
                    workspaceID: signature.workspaceID, taskOwnerID: signature.taskOwnerID,
                    workspaceOwnerID: signature.workspaceOwnerID
                ),
                published: policy,
                durationMilliseconds: PerformanceTelemetry.elapsedMilliseconds(since: startedAt)
            )
            lastPublishedBrowserSessionPolicy = BrowserSessionPolicyPublication(
                taskOwnerID: signature.taskOwnerID, workspaceOwnerID: signature.workspaceOwnerID,
                taskID: signature.taskID,
                workspaceID: signature.workspaceID,
                policy: policy
            )
            AppLogger.audit(.shelfBrowserPreview, category: "Browser", taskID: taskID,
                            fields: audit.fields, level: audit.level)
        }
    }
    private func handleBrowserPolicyTaskEventInsertion(_ insertion: DurableTaskEventInsertion) {
        guard browserSessionPolicyTaskProjection.record(insertion, selectedTaskID: selectedTask?.id) else { return }
        refreshBrowserSessionPolicy(source: "task_event_inserted")
    }
    func openGeneratedFile(_ path: String) {
        let url = URL(fileURLWithPath: path)
        switch TaskGeneratedFiles.shelfDestination(for: path) {
        case .browser?:
            guard canOpenGeneratedFileInShelf(.browser) else {
                NSWorkspace.shared.open(url)
                return
            }
            if usesWorkspaceShell { return openShelfPage(showing: url, source: "generated_file") }
            let taskID = selectedTask?.id
            let policy = currentBrowserSessionPolicy
            let session = browserSessionStore.session(
                for: taskID,
                pinnedToTask: isBrowserPinnedToTask,
                enabledBrowserAdapters: policy.enabledBrowserAdapters,
                githubReadOnlyMode: policy.githubReadOnlyMode,
                taskOwnerID: selectedTask?.persistentModelID,
                workspace: shelfOwner
            )
            session.load(url, source: "generated_file")
            if let taskID {
                let discoveryState = GeneratedHTMLDiscoveryState.discovered(preferredPath: path, taskID: taskID)
                selectedTaskPreferredHTMLPath = discoveryState.preferredPath
                lastGeneratedHTMLDiscoverySignature = discoveryState.signature
            }
            presentCanvas(.browser)
            syncBrowserPresentation()
            return
        case .files?:
            guard canOpenGeneratedFileInShelf(.files) else {
                NSWorkspace.shared.open(url)
                return
            }
            if usesWorkspaceShell { return openDocumentTab(url) }
            selectedTaskPreferredMarkdownPath = path
            selectedTaskHasMarkdownShelfContent = true
            let session = currentMarkdownSession
            presentCanvas(.markdown)
            let request = session.prepareLoad(url)
            Task { await session.load(request) }
            return

        case .query?:
            guard canOpenGeneratedFileInShelf(.query) else {
                NSWorkspace.shared.open(url)
                return
            }
            // The Query tab follows a task. Without one the file is only a text.
            if usesWorkspaceShell, selectedTask == nil { return openDocumentTab(url) }
            querySession.bindToTask(selectedTask?.id)
            selectedTaskPreferredQueryPath = path
            selectedTaskHasQueryShelfContent = true
            querySession.loadFile(url)
            if let selectedTask { shelfQuery.show(selectedTask.persistentModelID) }
            presentCanvas(.query)
            return

        case nil:
            NSWorkspace.shared.open(url)
        }
    }

    private func canOpenGeneratedFileInShelf(_ destination: TaskGeneratedFileShelfDestination?) -> Bool {
        TaskGeneratedFileOpenRouter.canOpenInShelf(
            destination: destination,
            policy: shelfAvailabilityPolicy,
            context: shelfAvailabilityContext
        )
    }

    func openWorkspaceFileInShelf(_ path: String) {
        let url = URL(fileURLWithPath: path).standardizedFileURL
        let taskID = selectedTask?.id
        guard canOpenGeneratedFileInShelf(.files) else {
            NSWorkspace.shared.open(url)
            AppLogger.audit(.gitChangedFileOpenedInShelf, category: "Git", taskID: taskID, fields: [
                "path": url.path,
                "result": FileManager.default.fileExists(atPath: url.path) ? "opened_system" : "missing_system"
            ], level: FileManager.default.fileExists(atPath: url.path) ? .info : .warning)
            return
        }
        AppLogger.audit(.gitChangedFileOpenedInShelf, category: "Git", taskID: taskID, fields: [
            "path": url.path,
            "result": FileManager.default.fileExists(atPath: url.path) ? "opened" : "missing"
        ], level: FileManager.default.fileExists(atPath: url.path) ? .info : .warning)
        if usesWorkspaceShell { return openDocumentTab(url) }
        selectedTaskPreferredMarkdownPath = url.path
        selectedTaskHasMarkdownShelfContent = true
        let session = currentMarkdownSession
        presentCanvas(.markdown)
        let request = session.prepareLoad(url)
        Task { await session.load(request) }
    }

    private func syncBrowserPresentation() {
        let policy = currentBrowserSessionPolicy
        if usesWorkspaceShell { return applyToPages(policy) }
        browserSessionStore.setPresented(
            activeWorkspaceCanvasItem == .browser,
            taskID: selectedTask?.id,
            pinnedToTask: isBrowserPinnedToTask,
            enabledBrowserAdapters: policy.enabledBrowserAdapters,
            githubReadOnlyMode: policy.githubReadOnlyMode,
            taskOwnerID: selectedTask?.persistentModelID,
            workspace: shelfOwner
        )
    }

    private func setBrowserPinnedToTask(_ pinnedToTask: Bool) {
        guard isBrowserPinnedToTask != pinnedToTask else { return }

        let previousSession = currentBrowserSession
        let previousAddress = previousSession.currentURL
        isBrowserPinnedToTask = pinnedToTask
        clearGeneratedHTMLDiscoveryState()

        let nextSession = currentBrowserSession
        if !previousAddress.isEmpty && nextSession.currentURL.isEmpty {
            nextSession.load(previousAddress)
        }

        syncBrowserPresentation()
        if pinnedToTask { refreshGeneratedHTMLAvailabilityForSelectedTask() }
    }

    private func setMarkdownPinnedToTask(_ pinnedToTask: Bool) {
        guard isMarkdownPinnedToTask != pinnedToTask else { return }

        let previousSession = currentMarkdownSession
        let previousURL = previousSession.fileURL
        isMarkdownPinnedToTask = pinnedToTask

        let nextSession = currentMarkdownSession
        if let previousURL, !nextSession.hasFile {
            nextSession.load(previousURL)
        }

        if pinnedToTask { refreshMarkdownShelfAvailabilityForSelectedTask() }
    }

    private func openWorkspaceConfiguration(_ workspace: Workspace) {
        navigateWorkspace { sceneSelection.openWorkspaceConfiguration(workspace) }
    }

    func selectWorkspaceFromSidebar(_ workspace: Workspace?) {
        navigateWorkspace { sceneSelection.openWorkspace(workspace) }
    }

    func openWorkspaceSection(
        _ section: WorkspaceSection, in workspace: Workspace? = nil, startsWithCursor: Bool = false
    ) {
        navigateWorkspace {
            sceneSelection.openSection(section, in: workspace, startsWithCursor: startsWithCursor)
        }
        // A click on the section shows the list, also from the page of a routine.
        if section == .routines, let id = sceneSelection.selectedWorkspace?.id { routinePages.showList(in: id) }
    }

    private func openAllTasks() {
        allTasksState.open()
        navigateWorkspace { sceneSelection.openAllTasks() }
    }

    func navigateWorkspace(_ intent: () -> Void) {
        let wasComposingWorkspaceApp = isComposingWorkspaceApp
        applySceneSelectionIntent(intent)
        clearWorkspaceAppSurfaceSideEffects(wasComposing: wasComposingWorkspaceApp)
    }

    private func clearWorkspaceAppSurfaceSelection() {
        let wasComposing = isComposingWorkspaceApp
        sceneSelection.clearWorkspaceAppSurface()
        clearWorkspaceAppSurfaceSideEffects(wasComposing: wasComposing)
    }

    private func clearWorkspaceAppSurfaceSideEffects(wasComposing: Bool) {
        if wasComposing {
            workspaceAppStudioSession.cancelGeneration()
            pendingAppPreviewPolicyRestore = false
        }
        closeAppPreview()
    }

    /// Opens the new-task composer, in `workspace` or, with none, in the one
    /// already selected. Selecting and composing are one transition, so a new
    /// task started from another workspace's row lands on its composer.
    private func startComposingTask(in workspace: Workspace? = nil) {
        guard !startsNothing(in: workspace ?? effectiveWorkspace) else { return }
        let wasComposingWorkspaceApp = isComposingWorkspaceApp
        setSelectedTask(nil, recordsFinalHomeTransition: false)
        sceneSelection.composeTask(workspace: workspace)
        clearWorkspaceAppSurfaceSideEffects(wasComposing: wasComposingWorkspaceApp)
        presentRightRail(rememberShelfState: false)
    }

    private func handleQuickRunTask(_ task: AgentTask) {
        promoteDraftBrowserSessionIfNeeded(to: task)
        setSelectedTask(task)
        runSingleTask(task)
    }

    func handleTaskCreated(_ task: AgentTask) {
        promoteDraftBrowserSessionIfNeeded(to: task)
        showCreatedTask(task)
    }

    func showCreatedTask(_ task: AgentTask) {
        setSelectedTask(task)
        presentRightRail(rememberShelfState: false)
    }

    private func promoteDraftBrowserSessionIfNeeded(to task: AgentTask) {
        // The composer of an open draft has the same page as that of a new task.
        if usesWorkspaceShell { return giveDraftPage(to: task) }
        guard sceneSelection.usesSharedComposerBrowser else { return }
        let wasPresented = activeWorkspaceCanvasItem == .browser
        let policy = currentBrowserSessionPolicy
        let promoted = browserSessionStore.promoteSharedSession(
            to: task.id,
            pinnedToTask: isBrowserPinnedToTask,
            isPresented: wasPresented,
            enabledBrowserAdapters: policy.enabledBrowserAdapters,
            githubReadOnlyMode: policy.githubReadOnlyMode,
            taskOwnerID: task.persistentModelID
        )
        guard promoted else { return }

        AppLogger.audit(.shelfBrowserPreview, category: "Browser", taskID: task.id, fields: [
            "event": "draft_browser_promoted",
            "source": "new_task_handoff",
            "pinned_to_task": String(isBrowserPinnedToTask),
            "was_presented": String(wasPresented)
        ])
    }

    private func openPlanCanvas(_ task: AgentTask) {
        let previousTaskID = selectedTask?.id
        let sameOwner = selectedTask?.persistentModelID == task.persistentModelID
        let currentCachedHasPlanContent = cachedHasCanvasContent
        let targetHasPlanContent: Bool
        if sameOwner {
            targetHasPlanContent = currentCachedHasPlanContent
        } else {
            targetHasPlanContent = TaskPlanService.reconstruct(for: task).plan != nil
        }
        guard targetHasPlanContent else { return }

        if sameOwner, activeWorkspaceCanvasItem == .plan, !usesWorkspaceShell {
            animatePanelChange {
                setActiveWorkspaceCanvasItem(nil, intent: .explicitUserChoice)
            }
            return
        }
        if !sameOwner {
            setSelectedTask(task)
            cachedHasCanvasContent = WorkspacePlanCanvasPresentationTransition.cachedHasPlanContentAfterTargetValidation(
                previousTaskID: previousTaskID,
                targetTaskID: task.id,
                currentCachedHasPlanContent: currentCachedHasPlanContent,
                targetHasPlanContent: targetHasPlanContent,
                ownerChanged: !sameOwner
            )
        }
        presentCanvas(.plan)
    }

    func openExistingTask(_ task: AgentTask) {
        setSelectedTask(task)
    }

    private func handlePendingExternalRoute() {
        guard let route = externalRouteStore.pendingRoute else { return }

        let resolution = externalRouteResolver.resolve(route, workspaces: workspaces)
        applyExternalRouteResolution(resolution)
        externalRouteStore.clear(route)
    }

    private func applyExternalRouteResolution(_ resolution: ContentExternalRouteResolution) {
        externalRouteNotice = resolution.noticeMessage
        switch resolution {
        case .openWorkspace(let workspace):
            openWorkspaceFromExternalRoute(workspace)

        case .openTask(let task):
            openTaskFromExternalRoute(task)

        case .createdTask(let task, let shouldRun):
            openTaskFromExternalRoute(task)
            if shouldRun {
                runSingleTask(task)
            }

        case .unresolved(let message):
            AppLogger.warning(message, category: "AppIntents")
        }
    }

    private func openWorkspaceFromExternalRoute(_ workspace: Workspace) {
        applyWorkspaceSelectionUpdate(workspaceSelectionCoordinator.open(workspace: workspace))
    }

    private func openTaskFromExternalRoute(_ task: AgentTask) {
        applyWorkspaceSelectionUpdate(workspaceSelectionCoordinator.open(task: task))
    }

    private func moveTaskToDraft(_ task: AgentTask) {
        setSelectedTask(nil, recordsFinalHomeTransition: false)
        DispatchQueue.main.async {
            setSelectedTask(task)
        }
    }

    // MARK: - Coordinator

    var coordinator: TaskLifecycleCoordinator {
        TaskLifecycleCoordinator(modelContext: modelContext, taskQueue: runtime.taskQueue)
    }

    private var sceneCoordinator: ContentSceneCoordinator {
        ContentSceneCoordinator(
            workspaces: workspaces,
            selectedTask: selectedTask,
            selectedWorkspace: selectedWorkspace,
            lastSelectedWorkspaceID: lastSelectedWorkspaceID,
            lastSelectedWorkspacePath: lastSelectedWorkspacePath
        )
    }

    private var workspaceSelectionCoordinator: ContentWorkspaceSelectionCoordinator {
        ContentWorkspaceSelectionCoordinator(
            selectedTask: selectedTask,
            selectedWorkspace: selectedWorkspace,
            isComposingTask: isComposingTask
        )
    }

    private var workspaceActionCoordinator: ContentWorkspaceActionCoordinator {
        ContentWorkspaceActionCoordinator(
            modelContext: modelContext,
            taskQueue: runtime.taskQueue,
            workspacesRoot: workspacesRoot
        )
    }

    private var externalRouteResolver: ContentExternalRouteResolver {
        ContentExternalRouteResolver(
            modelContext: modelContext,
            defaultRuntimeID: defaultRuntimeID,
            defaultModel: defaultModel,
            defaultBudget: defaultBudget
        )
    }

    private var hasUpdateBlockingWork: Bool {
        AppUpdateSafety.isInstallBlocked(
            queueIsProcessing: runtime.taskQueue.hasProcessingLoop || runtime.taskQueue.isStopping,
            activeWorkerCount: runtime.taskQueue.activeCount,
            activeTaskCount: runtime.taskQueue.activeTasks.count,
            runningTaskCount: runningTaskCount
        )
    }

    private func isUpdateBlockedNow() -> Bool {
        AppUpdateSafety.isInstallBlocked(
            queueIsProcessing: runtime.taskQueue.hasProcessingLoop || runtime.taskQueue.isStopping,
            activeWorkerCount: runtime.taskQueue.activeCount,
            activeTaskCount: runtime.taskQueue.activeTasks.count,
            runningTaskCount: fetchRunningTaskCount()
        )
    }

    private func fetchRunningTaskCount() -> Int {
        PerformanceTelemetry.measure(
            "update_safety_count",
            thresholdMilliseconds: 8
        ) {
            AppUpdateSafety.runningTaskCount(in: modelContext)
        }
    }

    func refreshRunningTaskCount() {
        runningTaskCount = AppUpdateSafety.heldRunningTaskCount(in: modelContext)
    }

    private func refreshUpdateSafetyHooks() {
        appUpdateController.configureSafety(
            isWorkActive: { isUpdateBlockedNow() },
            prepareForInstall: { prepareForAppUpdateInstall() }
        )
    }

    private func prepareForAppUpdateInstall() -> Bool {
        runningTaskCount = fetchRunningTaskCount()
        guard !hasUpdateBlockingWork else {
            AppLogger.audit(.appUpdateBlocked, category: "Updater", fields: [
                "reason": "active_work_preinstall"
            ], level: .warning)
            return false
        }

        runtime.taskScheduler.stop()
        for workspace in workspaces {
            WorkspacePersistenceCoordinator.flushPendingExport(
                workspace: workspace,
                modelContext: modelContext
            )
        }

        do {
            try WorkspacePersistenceCoordinator.saveAndAutoExportOrThrow(
                workspace: nil,
                modelContext: modelContext
            )
        } catch {
            AppLogger.audit(.appUpdateBlocked, category: "Updater", fields: [
                "reason": "swiftdata_save_failed",
                "error_type": String(describing: type(of: error))
            ], level: .error)
            return false
        }

        do {
            try WorkspaceRecoveryService.copyStoreBackup(
                at: WorkspaceRecoveryService.storeURL,
                label: "pre-update"
            )
            return true
        } catch {
            AppLogger.audit(.appUpdateBlocked, category: "Updater", fields: [
                "reason": "store_backup_failed",
                "error_type": String(describing: type(of: error))
            ], level: .error)
            return false
        }
    }

    // MARK: - Workspace Management

    private func createWorkspace() {
        newWorkspaceDraft.clear()
        showingNewWorkspace = true
    }

    /// An `.astra-share` import selects its workspace only when the user finishes
    /// reviewing it, so the composer-workspace flow outlives `importWorkspace()`
    /// until the last review sheet has closed.
    private func endComposerWorkspaceFlowUnlessReviewing() {
        if !packageImportPresentation.isActive { sceneSelection.endComposerWorkspaceFlow() }
    }

    private func resetNewWorkspaceDraft() {
        newWorkspaceDraft.clear()
        sceneSelection.endComposerWorkspaceFlow()
    }

    private func restoreWorkspaceSelection() {
        let restored = sceneCoordinator.restoredWorkspace()
        applyWorkspaceSelectionUpdate(workspaceSelectionCoordinator.restore(workspace: restored))
    }

    private func persistWorkspaceSelection() {
        let persistence = sceneCoordinator.persistence(for: selectedWorkspace)
        lastSelectedWorkspaceID = persistence.workspaceID
        lastSelectedWorkspacePath = persistence.workspacePath
    }

    private var resolvedRoot: String {
        workspaceActionCoordinator.resolvedRoot
    }

    private func finalizeNewWorkspace() {
        let outcome = createWorkspace(from: newWorkspaceDraft, source: "workspace_creation")
        workspaceCapabilityNotice = WorkspaceCapabilityNotice(outcome)
        guard outcome.didCreate else { return }
        showingNewWorkspace = false
        resetNewWorkspaceDraft()
    }

    @discardableResult
    private func finalizeOnboardingWorkspace(_ draft: NewWorkspaceDraft) -> WorkspaceCreationOutcome {
        createWorkspace(from: draft, source: "onboarding")
    }

    @discardableResult
    private func createWorkspace(from draft: NewWorkspaceDraft, source: String) -> WorkspaceCreationOutcome {
        let attempt = workspaceActionCoordinator.attemptWorkspaceCreation(from: draft, source: source)
        if let workspace = attempt.workspace { applyWorkspaceSelectionUpdate(workspaceSelectionCoordinator.create(workspace: workspace)) }
        return attempt.outcome
    }

    private func deleteWorkspace(_ ws: Workspace) {
        if !deleteWorkspaceIfSaved(ws) { workspaceDeletionFailure = WorkspaceArchiveWords.notDeleted }
    }

    /// Returns false when the deletion could not be saved: the workspace is
    /// still there.
    func deleteWorkspaceIfSaved(_ ws: Workspace) -> Bool {
        // Read before: nothing of a deleted workspace or task can be read.
        let filesOwnerID = ws.persistentModelID, filesID = ws.id
        let selectionAfter = workspaceSelectionCoordinator.deleting(ws)
        let result = coordinator.deleteWorkspace(ws, existingWorkspaces: workspacesInBarOrder)
        guard result.persisted else { return false }
        markdownSessionStore.releaseSession(forWorkspaceID: filesID, ownerID: filesOwnerID)
        rightPanel.forgetShelf(of: ShelfFilesOwner(id: filesID, ownerID: filesOwnerID))
        WorkspacePageStore.closeAll(of: ShelfFilesOwner(id: filesID, ownerID: filesOwnerID))
        browserSessionStore.releaseSession(of: ShelfFilesOwner(id: filesID, ownerID: filesOwnerID))
        applyWorkspaceSelectionUpdate(selectionAfter(result.nextWorkspace))
        return true
    }

    private func importWorkspace() {
        let urls = WorkspaceImportPanel.selectedURLs()
        guard !urls.isEmpty else { return }

        // .astra-share packages get the review-before-import flow (each selected
        // one reviewed in turn); everything else stays on the legacy path.
        let partition = WorkspacePackageImportRouting.partition(urls)
        if !partition.packageURLs.isEmpty {
            packageImportPresentation.request(partition.packageURLs.map(WorkspacePackageImportRequest.init(url:)))
        }
        guard !partition.legacyURLs.isEmpty else { return }

        let result = workspaceActionCoordinator.importWorkspaces(
            from: partition.legacyURLs,
            existingWorkspaces: workspaces,
            askDuplicateAction: WorkspaceDuplicateActionPrompt.ask
        )
        applyWorkspaceSelectionUpdate(workspaceSelectionCoordinator.importWorkspace(result.selectedWorkspace))
    }

    private func applyWorkspaceSelectionUpdate(_ update: ContentWorkspaceSelectionUpdate) {
        showPageBesideShelf()
        let previousTaskID = selectedTask?.id
        let previousOwnerID = selectedTask?.persistentModelID
        if previousOwnerID != update.selectedTask?.persistentModelID {
            TaskOpenResponsivenessTelemetry.beginForSelection(task: update.selectedTask, source: "workspace_selection", scope: taskOpenResponsivenessScope)
        }
        let transitionTask = TaskOpenResponsivenessTelemetry.shouldMeasureSelectionTransition(previousTaskID: previousTaskID, nextTaskID: update.selectedTask?.id) ? update.selectedTask : nil
        let sceneUpdate = measurePreShellNavigation(for: transitionTask) {
            updateCanvasForTaskSelectionChange(previousTaskID: previousTaskID, nextTaskID: update.selectedTask?.id,
                ownerChanged: previousOwnerID != update.selectedTask?.persistentModelID)
            let sceneUpdate = sceneSelection.apply(update)
            if previousOwnerID != update.selectedTask?.persistentModelID {
                handleSelectedTaskIdentityChanged(to: update.selectedTask)
            }
            markTaskRead(update.selectedTask)
            return sceneUpdate
        }
        if sceneUpdate.clearedWorkspaceAppSurface {
            clearWorkspaceAppSurfaceSideEffects(wasComposing: sceneUpdate.cancelledWorkspaceAppComposer)
        }
        if update.shouldPresentRightRail {
            presentRightRail(
                rememberShelfState: update.shouldRememberShelfStateWhenPresentingRightRail
            )
        }
    }

    private func applySceneSelectionIntent(_ intent: () -> Void) {
        showPageBesideShelf()
        let selectionStart = TaskOpenResponsivenessTelemetry.captureSelectionStart()
        let previousTaskID = selectedTask?.id
        let previousOwnerID = selectedTask?.persistentModelID
        let isComposingTaskForTransition = isComposingTask
        intent()
        guard previousOwnerID != selectedTask?.persistentModelID else { return }
        TaskOpenResponsivenessTelemetry.beginForSelection(task: selectedTask, source: "scene_selection",
                                                          scope: taskOpenResponsivenessScope, selectionStart: selectionStart)
        updateCanvasForTaskSelectionChange(
            previousTaskID: previousTaskID,
            nextTaskID: selectedTask?.id,
            ownerChanged: previousOwnerID != selectedTask?.persistentModelID,
            isComposingTaskForTransition: isComposingTaskForTransition
        )
        handleSelectedTaskIdentityChanged(to: selectedTask)
        markTaskRead(selectedTask)
        if let selectedTask {
            TaskOpenResponsivenessTelemetry.recordPhase("pre_shell_navigation", task: selectedTask,
                                                        scope: taskOpenResponsivenessScope,
                                                        startedAtUptimeNanoseconds: selectionStart.uptimeNanoseconds)
        }
    }
    // MARK: - Task Actions
    private func setSelectedTask(_ task: AgentTask?, recordsFinalHomeTransition: Bool = true) {
        showPageBesideShelf()
        let previousOwnerID = selectedTask?.persistentModelID
        let previousTaskID = selectedTask?.id
        if previousTaskID != task?.id {
            TaskOpenResponsivenessTelemetry.beginForSelection(task: task, source: "task_selection", scope: taskOpenResponsivenessScope)
            if task == nil, recordsFinalHomeTransition {
                beginScreenTransition(destination: "workspace_home", source: "task_selection_cleared",
                                      taskID: nil, usesSelectedTask: false,
                                      panels: .init(previous: currentRightPanelName, next: currentRightPanelName))
            }
        }
        let transitionTask = TaskOpenResponsivenessTelemetry.shouldMeasureSelectionTransition(
            previousTaskID: previousTaskID, nextTaskID: task?.id) ? task : nil
        measurePreShellNavigation(for: transitionTask) {
            updateCanvasForTaskSelectionChange(
                previousTaskID: previousTaskID,
                nextTaskID: task?.id,
                ownerChanged: previousOwnerID != task?.persistentModelID,
                recordsTransition: recordsFinalHomeTransition
            )
            let wasComposingWorkspaceApp = isComposingWorkspaceApp
            sceneSelection.openTask(task)
            clearWorkspaceAppSurfaceSideEffects(wasComposing: wasComposingWorkspaceApp)
            if previousTaskID != task?.id || previousOwnerID != task?.persistentModelID {
                handleSelectedTaskIdentityChanged(to: task)
            }
            markTaskRead(task)
        }
    }
    private func measurePreShellNavigation<T>(for task: AgentTask?, _ work: () -> T) -> T {
        TaskOpenResponsivenessTelemetry.measurePhase("pre_shell_navigation", task: task, scope: taskOpenResponsivenessScope, work)
    }

    private func updateCanvasForTaskSelectionChange(
        previousTaskID: UUID?,
        nextTaskID: UUID?,
        ownerChanged: Bool = false,
        isComposingTaskForTransition: Bool? = nil,
        recordsTransition: Bool = true
    ) {
        guard !usesWorkspaceShell, ownerChanged || previousTaskID != nextTaskID else { return }
        let nextCanvasItem = WorkspaceCanvasItemSelectionTransition.itemAfterTaskSelectionChange(
            currentItem: activeWorkspaceCanvasItem,
            previousTaskID: previousTaskID,
            nextTaskID: nextTaskID,
            isComposingTask: isComposingTaskForTransition ?? isComposingTask,
            ownerChanged: ownerChanged
        )
        if nextCanvasItem != activeWorkspaceCanvasItem {
            if recordsTransition {
                beginScreenTransitionIfNeeded(
                    to: nextCanvasItem,
                    source: "task_selection_shelf_clear",
                    baseDestination: nextTaskID == nil ? "workspace_home" : "task_chat",
                    taskID: nextTaskID,
                    usesSelectedTask: false
                )
            }
            rightPanel.setActiveCanvasItem(nextCanvasItem)
            workspaceCanvasPreferenceService.apply(.transient, item: nextCanvasItem, for: selectedTask)
            if recordsTransition { screenTransitionCoordinator.stateCommitted() }
        }
    }

    private func handleSelectedTaskIdentityChanged(to task: AgentTask?) {
        clearGeneratedHTMLDiscoveryState()
        browserSessionPolicyRefreshTask?.cancel(); _ = browserSessionPolicyRefreshGate.begin()
        bindTaskScopedSessions(to: task?.id)
        syncBrowserPresentation()
        refreshMarkdownShelfAvailabilityForSelectedTask()
        refreshQueryShelfAvailabilityForSelectedTask()
        refreshGeneratedHTMLAvailabilityForSelectedTask()
        restoreRememberedWorkspaceCanvasItemIfAvailable()
    }
    private func bindTaskScopedSessions(to taskID: UUID?) {
        if !usesWorkspaceShell {
            currentBrowserSession.bindToTask(taskID, ownerID: selectedTask?.persistentModelID)
            currentMarkdownSession.bindToTask(taskID, ownerID: selectedTask?.persistentModelID)
        }
        querySession.bindToTask(taskID)
    }

    private func markSelectedTaskReadIfNeeded() {
        markTaskRead(selectedTask)
    }

    private func markTaskRead(_ task: AgentTask?) {
        guard let task, task.unreadAt != nil else { return }
        TaskOpenResponsivenessTelemetry.measurePhase(
            "mark_task_read_persistence",
            task: task,
            scope: taskOpenResponsivenessScope
        ) {
            taskReadStateService.markRead(task)
        }
    }

    private func runQueue() {
        applySettings()
        coordinator.runQueue()
        refreshRunningTaskCount()
    }

    private func runSingleTask(_ task: AgentTask) {
        applySettings()
        coordinator.runSingleTask(task)
        refreshRunningTaskCount()
    }
    private func cancelTask(_ task: AgentTask) {
        coordinator.cancelTask(task)
        refreshRunningTaskCount()
    }

    private func retryTask(_ task: AgentTask) {
        coordinator.retryTask(task)
        refreshRunningTaskCount()
    }

    private func resumeTask(_ task: AgentTask) {
        coordinator.resumeTask(task)
        refreshRunningTaskCount()
    }

    private func approveTask(_ task: AgentTask) {
        coordinator.approveTask(task)
        refreshRunningTaskCount()
    }

    private func deleteTask(_ task: AgentTask) {
        let filesOwnerID = task.persistentModelID
        let deletedTaskID = task.id, wasSelected = selectedTask?.persistentModelID == filesOwnerID
        // Selection clears only as the deletion happens. A failed save puts the
        // task back, so it is reselected and the user is told it was kept.
        let deleted = coordinator.deleteTask(task) { if wasSelected { setSelectedTask(nil) } }
        refreshRunningTaskCount()
        guard deleted else {
            if wasSelected, selectedTask?.persistentModelID != filesOwnerID, !task.isDeleted { setSelectedTask(task) }
            taskDeletionFailure = "ASTRA couldn't save the deletion, so \"\(task.title)\" was kept."
            return
        }
        // Release the task's browser (WebContent process + bridge listener) and
        // markdown sessions; otherwise they leak until the window closes.
        browserSessionStore.releaseSession(for: deletedTaskID, ownerID: filesOwnerID)
        markdownSessionStore.releaseSession(for: deletedTaskID, ownerID: filesOwnerID)
        // Its page stays in the shelf, and is private again.
        TaskPages.shared.forget(ShelfBrowserOwner(taskID: deletedTaskID, modelID: filesOwnerID))
    }

    private func requestDeleteTask(_ task: AgentTask) {
        let linkedSchedules = coordinator.activeSameThreadSchedules(for: task)
        guard !linkedSchedules.isEmpty else {
            deleteTask(task)
            return
        }
        linkedScheduleWarning = LinkedScheduleWarning(task: task, schedules: linkedSchedules, action: .delete)
    }

    private func toggleDone(_ task: AgentTask) {
        setDoneState(task, to: !task.isDone)
    }

    private func setDoneState(_ task: AgentTask, to isDone: Bool) {
        guard task.isDone != isDone else { return }

        if !isDone {
            coordinator.setDoneState(task, to: false)
            refreshRunningTaskCount()
            return
        }

        // A person who read today's answer closes the task. The next answer of its
        // routine opens it again, so the pages of routines ask nothing here.
        let linkedSchedules = usesWorkspaceShell ? [] : coordinator.activeSameThreadSchedules(for: task)
        guard !linkedSchedules.isEmpty else {
            coordinator.setDoneState(task, to: true)
            refreshRunningTaskCount()
            return
        }

        linkedScheduleWarning = LinkedScheduleWarning(task: task, schedules: linkedSchedules, action: .markDone)
    }

    private func setManyDone(_ tasks: [AgentTask], to isDone: Bool) -> [AgentTask] {
        let changed = coordinator.setDoneState(tasks, to: isDone)
        if !changed.isEmpty { refreshRunningTaskCount() }
        return changed
    }

    private func pauseSchedulesAndContinue(_ warning: LinkedScheduleWarning) {
        coordinator.pauseSchedules(warning.schedules)

        switch warning.action {
        case .markDone:
            coordinator.setDoneState(warning.task, to: true)
            refreshRunningTaskCount()
        case .delete:
            deleteTask(warning.task)
        }
    }

    private func runStoreMaintenanceIfNeeded() {
        runtime.runStoreMaintenanceIfNeeded(
            modelContext: modelContext,
            isUITestingSeededLaunch: isUITestingSeededLaunch
        )
    }

    private func backfillThreadTitlesIfNeeded() {
        runtime.backfillThreadTitlesIfNeeded(
            coordinator: coordinator,
            claudePath: claudePath,
            copilotPath: copilotPath,
            providerSettings: providerSettingsSnapshot.providerSettings,
            defaultRuntimeID: defaultRuntimeID,
            validationModel: validationModel,
            isUITestingSeededLaunch: isUITestingSeededLaunch
        )
    }

    private func handleSelectedWorkspaceChanged() {
        let selectedWorkspaceID: UUID? = selectedWorkspace?.id
        let taskWorkspaceID: UUID? = selectedTask?.workspace?.id
        if selectedTask != nil, taskWorkspaceID != selectedWorkspaceID {
            setSelectedTask(nil)
        }
        // Switching away from an app surface exits App Studio/detail. Workspace
        // changes caused by app/app-studio intents are already bound to the new
        // workspace and must not clear themselves via this observer.
        if sceneSelection.shouldClearWorkspaceAppSurfaceAfterWorkspaceChange {
            clearWorkspaceAppSurfaceSelection()
        }
        // Whether a change leaves the composer is decided by the transition that
        // made it (`SceneSelectionModel`), so this reaction only follows up.
        enterUITestComposerIfNeeded()
        invalidateActiveWorkspaceCanvasItemIfUnavailable(remember: false)
        persistWorkspaceSelection()
    }

    private func handleWorkspaceSelectionSignatureChanged() {
        restoreWorkspaceSelection()
        enterUITestComposerIfNeeded()
        handlePendingExternalRoute()
    }

    private func handleAppear() {
        cachedHasCanvasContent = selectedTask.flatMap { TaskPlanService.reconstruct(for: $0).plan } != nil
        applySecurityGateDefaultIfNeeded()
        applySettings()
        seedTestDataIfNeeded()
        // Run the destructive store maintenance (draft prune + import dedup)
        // BEFORE restoring selection, so it can never delete the task that
        // `restoreWorkspaceSelection` is about to point `selectedTask` at.
        runStoreMaintenanceIfNeeded()
        logStoreScaleSnapshotIfNeeded()
        restoreWorkspaceSelection()
        refreshMarkdownShelfAvailabilityForSelectedTask()
        refreshQueryShelfAvailabilityForSelectedTask()
        refreshGeneratedHTMLAvailabilityForSelectedTask()
        restoreRememberedWorkspaceCanvasItemIfAvailable()
        backfillThreadTitlesIfNeeded()
        refreshProviderModelsInBackground()
        enterUITestComposerIfNeeded()
        sceneSelection.openLaunchComposerOnce()
        rightPanel.finishLaunchLanding()
        runtime.loadPluginCatalog()
        refreshRunningTaskCount()
        handlePendingExternalRoute()
        refreshUpdateSafetyHooks()
        // Defer Sparkle's network probe ~3s after first appear so it doesn't
        // compete with launch I/O. Non-development channels only (dev already
        // disables updates in AppUpdateController.disabledReason). Scheduled
        // once per view instance; the controller's hasProbedForUpdates guard
        // keeps the actual probe single-fire regardless.
        if !didScheduleUpdateProbe, AppChannel.current != .development {
            didScheduleUpdateProbe = true
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                appUpdateController.probeForUpdatesOnce()
            }
        }
        // Post-launch chores moved off ASTRAApp.init() so they don't block the
        // first frame. Wrapped in a Task so they run on a later runloop turn,
        // after this frame is presented. Run-once-guarded inside.
        Task { @MainActor in
            await ASTRAApp.recoverInterruptedWork(modelContext: modelContext, taskQueue: runtime.taskQueue)
            runtime.startScheduler(modelContext: modelContext)
            runtime.taskQueue.replayRecoveredTurns(modelContext: modelContext)
            refreshRunningTaskCount()
            await ASTRAApp.runDeferredStartupMigrations(modelContext: modelContext)
        }
    }

    private func logStoreScaleSnapshotIfNeeded() {
        guard !didLogStoreScaleSnapshot else { return }
        didLogStoreScaleSnapshot = true
        Task { @MainActor in
            await Task.yield()
            StoreScalePerformanceSnapshot.log(modelContext: modelContext)
        }
    }

    private func applySecurityGateDefaultIfNeeded() {
        guard !securityGateDefaultedToReview else { return }
        skipPermissions = false
        securityGateDefaultedToReview = true
    }

    // MARK: - Seeding

    private var isUITestingSeededLaunch: Bool {
        let args = ProcessInfo.processInfo.arguments
        let testFlags = ["--uitesting-launch-waits", "--uitesting-seed", "--uitesting-phase1", "--uitesting-phase2", "--uitesting-phase3"]
        return args.contains(where: { testFlags.contains($0) })
    }

    private func enterUITestComposerIfNeeded() {
        guard isUITestingSeededLaunch, selectedWorkspace != nil else { return }

        setSelectedTask(nil)
        sceneSelection.composeTask()
    }

    private func seedTestDataIfNeeded() {
        let args = ProcessInfo.processInfo.arguments
        guard isUITestingSeededLaunch else { return }

        let phaseDirs: [(String, String)] = [
            ("--uitesting-phase1", "/tmp/uitest_phase1"),
            ("--uitesting-phase2", "/tmp/uitest_phase2"),
            ("--uitesting-phase3", "/tmp/uitest_phase3")
        ]
        for (flag, dir) in phaseDirs {
            if args.contains(flag) {
                try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            }
        }

        let descriptor = FetchDescriptor<AgentTask>()
        guard (try? modelContext.fetchCount(descriptor)) == 0 else {
            let wsDescriptor = FetchDescriptor<Workspace>()
            if let existing = try? modelContext.fetch(wsDescriptor).first {
                sceneSelection.openWorkspace(existing)
                enterUITestComposerIfNeeded()
            }
            return
        }

        let testPath: String
        if args.contains("--uitesting-launch-waits") {
            testPath = NSTemporaryDirectory() + "astra-launch-ui-" + UUID().uuidString
            try? FileManager.default.createDirectory(atPath: testPath, withIntermediateDirectories: true)
        } else if args.contains("--uitesting-phase1") {
            testPath = "/tmp/uitest_phase1"
        } else if args.contains("--uitesting-phase2") {
            testPath = "/tmp/uitest_phase2"
        } else if args.contains("--uitesting-phase3") {
            testPath = "/tmp/uitest_phase3"
        } else {
            testPath = "/tmp"
        }

        let ws = Workspace(name: "Test Workspace", primaryPath: testPath)
        modelContext.insert(ws)
        sceneSelection.openWorkspace(ws)
        enterUITestComposerIfNeeded()

        if args.contains("--uitesting-launch-waits"), Bundle.main.bundleIdentifier == "com.coral.ASTRA.dev" {
            let task = RuntimeLaunchUIFixture.install(workspace: ws, context: modelContext)
            WorkspacePersistenceCoordinator.saveWithoutAutoExport(modelContext: modelContext)
            setSelectedTask(task)
            return
        }

        if args.contains("--uitesting-seed") {
            let runtime = AgentRuntimeAdapterRegistry.registeredRuntime(rawValue: defaultRuntimeID)
            let task = AgentTask(
                title: "Seeded Task",
                goal: "UI test task",
                workspace: ws,
                tokenBudget: TaskExecutionDefaults.tokenBudget,
                model: RuntimeModelAvailability.defaultModel(for: runtime),
                runtime: runtime
            )
            TaskStateMachine.enqueueFromUITestSeed(task, modelContext: modelContext)
            modelContext.insert(task)
        }
        WorkspacePersistenceCoordinator.saveAndAutoExport(workspace: ws, modelContext: modelContext)
    }

    private func applySettings() {
        runtime.applySettings(
            claudePath: claudePath,
            copilotPath: copilotPath,
            providerSettings: providerSettingsSnapshot.providerSettings,
            defaultRuntimeID: defaultRuntimeID,
            timeoutSeconds: timeoutSeconds,
            validationModel: validationModel,
            skipPermissions: skipPermissions,
            defaultPolicyLevelRaw: defaultAgentPolicyLevelRaw
        )
        refreshProviderModelsInBackground()
    }

    private func refreshProviderModelsInBackground() {
        guard !isUITestingSeededLaunch else { return }
        let providerSettings = providerSettingsSnapshot.providerSettings
        for runtime in AgentRuntimeAdapterRegistry.runtimeIDs {
            refreshRuntimeModelsInBackground(runtime, providerSettings: providerSettings)
        }
    }

    private func refreshRuntimeModelsInBackground(
        _ runtime: AgentRuntimeID,
        providerSettings: AgentRuntimeProviderSettings
    ) {
        let resolvedExecutablePath = resolvedRuntimeExecutablePath(
            for: runtime,
            providerSettings: providerSettings
        )
        guard FileManager.default.isExecutableFile(atPath: resolvedExecutablePath) else { return }

        let signature = providerSettingsSnapshot.modelRefreshSignature(
            runtime: runtime,
            executablePath: resolvedExecutablePath,
        )
        guard runtimeModelRefreshTasks[runtime] == nil,
              lastRuntimeModelRefreshSignatures[runtime] != signature else { return }
        lastRuntimeModelRefreshSignatures[runtime] = signature

        var configuration = providerSettingsSnapshot.readinessConfiguration(for: runtime)
        configuration.providerSettings = providerSettings
        runtimeModelRefreshTasks[runtime] = Task {
            _ = await AgentRuntimeAdapterRegistry
                .adapter(for: runtime)
                .modelAvailabilityCheck(configuration: configuration)
            await MainActor.run {
                runtimeModelRefreshTasks[runtime] = nil
            }
        }
    }

    private func resolvedRuntimeExecutablePath(
        for runtime: AgentRuntimeID,
        providerSettings: AgentRuntimeProviderSettings
    ) -> String {
        let configuredPath = providerSettings.executablePath(for: runtime)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard configuredPath.isEmpty else { return configuredPath }

        switch AgentRuntimeAdapterRegistry.descriptor(for: runtime).executableName {
        case "claude":
            return RuntimePathResolver.detectClaudePath()
        case "copilot":
            return CopilotCLIRuntime.detectPath()
        case let executableName:
            return RuntimePathResolver.detectExecutablePath(named: executableName)
        }
    }
}

/// Fallback for when the sidebar footer is off screen — see the `.collapsed` gate above.
private struct CollapsedSidebarUpdateToolbar: ToolbarContent {
    @ObservedObject var appUpdateController: AppUpdateController

    let onCheckForUpdates: () -> Void

    var body: some ToolbarContent {
        if appUpdateController.shouldShowUpdateButton {
            ToolbarItem(placement: .primaryAction) {
                Button(action: onCheckForUpdates) {
                    Label(appUpdateController.buttonTitle, systemImage: "arrow.down.circle")
                }
                .help(appUpdateController.statusMessage ?? "Install the available ASTRA update")
                .accessibilityIdentifier("AppUpdateButton")
            }.astraWithoutSharedBackground()
        }
    }
}

private struct ContentDetailAreaView: View {
    let selectedTask: AgentTask?
    let taskOpenResponsivenessScope: UUID
    let filesShelfResponsivenessScope: UUID
    let effectiveWorkspace: Workspace?
    let detailPresentation: ContentDetailPresentation
    let shellPages: WorkspaceShellPages?
    let screenTransitionCoordinator: ScreenTransitionCoordinator
    let taskQueue: TaskQueue
    @ObservedObject var browserSession: ShelfBrowserSession
    @Binding var isBrowserPinnedToTask: Bool
    @ObservedObject var markdownSession: ShelfMarkdownSession
    @Binding var isMarkdownPinnedToTask: Bool
    @ObservedObject var querySession: ShelfQuerySession
    let queryUtilityRuntime: AgentUtilityRuntimeConfiguration
    let sshReloadTrigger: Int
    var isConfigurationPresented: Bool = false
    @Binding var isRightRailPresented: Bool
    @Binding var activeCanvasItem: WorkspaceCanvasItem?
    let isPlanCanvasVisible: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage(AppStorageKeys.planShelfWidth) private var planShelfStoredWidth = Double(WorkspaceCanvasItem.plan.idealWidth)
    @AppStorage(AppStorageKeys.browserShelfWidth) private var browserShelfStoredWidth = Double(WorkspaceCanvasItem.browser.idealWidth)
    @AppStorage(AppStorageKeys.markdownShelfWidth) private var markdownShelfStoredWidth = Double(WorkspaceCanvasItem.markdown.idealWidth)
    @AppStorage(AppStorageKeys.queryShelfWidth) private var queryShelfStoredWidth = Double(WorkspaceCanvasItem.query.idealWidth)
    @AppStorage(AppStorageKeys.appPreviewShelfWidth) private var appPreviewShelfStoredWidth = Double(WorkspaceCanvasItem.appPreview.idealWidth)
    @AppStorage(AppStorageKeys.rightRailWidth) private var rightRailStoredWidth = 0.0
    @State private var shelfDragStartWidth: CGFloat?
    @State private var shelfTransientWidth: CGFloat?
    @State private var shelfDragShouldDismiss = false
    @State private var resizingShelfItem: WorkspaceCanvasItem?
    @State private var rightRailDragStartWidth: CGFloat?
    @State private var rightRailTransientWidth: CGFloat?
    @State private var isResizingRightRail = false
    @StateObject private var markdownFileIndex = ShelfFileIndexController()

    let onQuickRun: (AgentTask) -> Void
    let onTaskCreated: (AgentTask) -> Void
    let onAddSSHConnection: () -> Void
    let onManageSkills: () -> Void
    let onRunTask: (AgentTask) -> Void
    let onCancelTask: (AgentTask) -> Void
    let onRetryTask: (AgentTask) -> Void
    let onResumeTask: (AgentTask) -> Void
    let onApproveTask: (AgentTask) -> Void
    let onOpenPlan: (AgentTask) -> Void
    let onToggleDone: (AgentTask) -> Void
    let onMoveToDraft: (AgentTask) -> Void
    let onForkTask: (AgentTask) -> Void
    let onCreateTask: () -> Void
    var onOpenWorkspaceApp: ((WorkspaceApp) -> Void)?
    let onOpenTask: (AgentTask) -> Void
    let onDeleteTask: (AgentTask) -> Void
    let onSetDoneState: (AgentTask, Bool) -> Void
    let onSetManyDone: ([AgentTask], Bool) -> [AgentTask]
    let onRunQueue: () -> Void
    let onConfigure: () -> Void
    let onNewSchedule: () -> Void
    let onEditSchedule: (TaskSchedule) -> Void
    let onManageCapabilities: () -> Void
    let onEditWorkspace: () -> Void
    let onOpenConfigureTab: (ConfigureTab, UUID?) -> Void
    let onOpenCapabilityPackage: (String) -> Void
    let onNewSSHConnection: () -> Void
    let onEditSSHConnection: (SSHConnection) -> Void
    let onCreateWorkspace: () -> Void
    let onImportWorkspace: () -> Void
    let onOpenGeneratedFile: (String) -> Void
    let canOpenGeneratedFileInShelf: (TaskGeneratedFileShelfDestination?) -> Bool
    let onOpenWorkspaceFile: (String) -> Void
    @ObservedObject var studioSession: WorkspaceAppStudioSession
    let onStartWorkspaceAppStudio: (String?) -> Void
    let onStartMCPInstallReview: (MCPInstallChatRequest) -> Void
    let onReportProblem: (
        AgentTask, FeedbackReportPrefill, UUID?, RuntimeFeedbackPersistedEvidence?, Date?
    ) -> Void
    let onPublishApp: (_ seedSampleData: Bool) -> Void
    let onDraftChanged: () -> Void
    let onCancelStudio: () -> Void

    private static let contentMinWidth: CGFloat = 480

    /// With workspace navigation `WorkspaceShellPanels` lays out and draws the
    /// panels, and this view only leaves room for them.
    @Environment(\.workspaceSidePanelWidths) private var sidePanels
    private var usesSidePanels: Bool { shellPages != nil }

    var body: some View {
        GeometryReader { proxy in
            let availableWidth = proxy.size.width
            let activePanel = activeRightPanel
            let usesInspectorOverlay = activePanel?.isContext == true
                && PanelLayoutGeometry.shouldOverlayInspector(
                    detailAreaWidth: availableWidth,
                    minimumDetailWidth: Self.contentMinWidth
                )
            let dockedPanelWidth = usesSidePanels ? sidePanels.total : activePanel.flatMap { panel in
                usesInspectorOverlay ? nil : rightPanelWidth(for: panel, availableWidth: availableWidth, isOverlay: false)
            } ?? 0
            let layoutMode = usesSidePanels
                ? WorkspaceRightPanelLayoutMode.resolve(sidePanels: sidePanels, detailPresentation: detailPresentation)
                : WorkspaceRightPanelLayoutMode.resolve(
                    panel: activePanel,
                    usesInspectorOverlay: usesInspectorOverlay,
                    detailPresentation: detailPresentation
                )
            let detailProposalWidth = layoutMode.detailProposalWidth(
                availableWidth: availableWidth, panelWidth: dockedPanelWidth
            )
            let detailUnobscuredWidth = layoutMode.detailUnobscuredWidth(availableWidth: availableWidth, panelWidth: dockedPanelWidth)
            let transitionMode = WorkspaceRightPanelTransitionMode.resolve(usesInspectorOverlay: usesInspectorOverlay)
            ZStack(alignment: .trailing) {
                detailContent
                    .environment(\.taskChatUnobscuredWidth, detailUnobscuredWidth)
                    .frame(width: detailProposalWidth, height: proxy.size.height)
                    .frame(width: proxy.size.width, height: proxy.size.height, alignment: .leading)
                    .clipped()
                if let activePanel, !usesInspectorOverlay {
                    rightPanel(
                        activePanel,
                        width: dockedPanelWidth,
                        availableWidth: availableWidth,
                        isOverlay: false
                    )
                    .zIndex(1)
                }

                if let activePanel, usesInspectorOverlay {
                    let overlayWidth = rightPanelWidth(for: activePanel, availableWidth: availableWidth, isOverlay: true)
                    inspectorOverlayScrim
                    rightPanel(
                        activePanel,
                        width: overlayWidth,
                        availableWidth: availableWidth,
                        isOverlay: true
                    )
                    .padding(.trailing, PanelLayoutGeometry.inspectorOverlayHorizontalMargin)
                    .transition(panelSlideTransition)
                    .zIndex(1)
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
            .animation(
                transitionMode.animatesPanel ? panelAnimation : nil,
                value: activeRightPanel
            )
            .onChange(of: ScreenTransitionLayout(mode: String(describing: layoutMode), detailWidth: Double(detailProposalWidth), panelWidth: Double(dockedPanelWidth)), initial: true) { screenTransitionCoordinator.recordLayout($1) }
        }
        .background(Stanford.panelBackground)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onChange(of: activeCanvasItem) { oldValue, newValue in
            guard !usesSidePanels, oldValue == .markdown, newValue != .markdown else { return }
            markdownFileIndex.cancel(
                responsivenessScope: filesShelfResponsivenessScope,
                reason: "shelf_closed"
            )
            markdownSession.cancelPendingDocumentLoad()
        }
    }

    private var activeRightPanel: WorkspaceRightPanel? {
        if usesSidePanels { return nil }
        if let activeCanvasItem {
            return .canvas(activeCanvasItem)
        }
        if isRightRailPresented, let workspace = effectiveWorkspace {
            return .context(workspace.id)
        }
        return nil
    }

    private func rightPanelWidth(
        for panel: WorkspaceRightPanel,
        availableWidth: CGFloat,
        isOverlay: Bool
    ) -> CGFloat {
        switch panel {
        case .canvas(let item):
            return shelfWidth(for: item, availableWidth: availableWidth)
        case .context:
            if isOverlay {
                return PanelLayoutGeometry.inspectorOverlayWidth(for: availableWidth)
            }
            return rightRailWidth(availableWidth: availableWidth)
        }
    }

    @ViewBuilder
    private func rightPanel(
        _ panel: WorkspaceRightPanel,
        width: CGFloat,
        availableWidth: CGFloat,
        isOverlay: Bool
    ) -> some View {
        switch panel {
        case .canvas(let item):
            shelfPanel(for: item, width: width, availableWidth: availableWidth)
        case .context:
            if let workspace = effectiveWorkspace {
                rightRail(
                    workspace: workspace,
                    width: width,
                    availableWidth: availableWidth,
                    isOverlay: isOverlay
                )
            }
        }
    }

    private func rightRail(
        workspace: Workspace,
        width: CGFloat,
        availableWidth: CGFloat,
        isOverlay: Bool
    ) -> some View {
        WorkspaceRightRailView(
            workspace: workspace,
            heldTask: selectedTask,
            onConfigure: onConfigure,
            onEditWorkspace: onEditWorkspace,
            onNewSchedule: onNewSchedule,
            onEditSchedule: onEditSchedule,
            onManageCapabilities: onManageCapabilities,
            onOpenConfigureTab: onOpenConfigureTab,
            onOpenCapabilityPackage: onOpenCapabilityPackage,
            onTaskCreated: onTaskCreated,
            onOpenWorkspaceFile: onOpenWorkspaceFile,
            onOpenGeneratedFile: onOpenGeneratedFile,
            onNewSSHConnection: onNewSSHConnection,
            onEditSSHConnection: onEditSSHConnection,
            sshReloadTrigger: sshReloadTrigger,
            isConfigurationPresented: isConfigurationPresented,
            isCompact: isOverlay || width <= PanelLayoutGeometry.inspectorMinColumnWidth + 8,
            onDismiss: isOverlay ? { isRightRailPresented = false } : nil
        )
        .id(workspace.id)
        .frame(width: width)
        .overlay(alignment: .leading) {
            if !isOverlay {
                rightRailResizeHandle(availableWidth: availableWidth)
            }
        }
    }

    private func rightRailWidth(availableWidth: CGFloat) -> CGFloat {
        let storedWidth = CGFloat(rightRailStoredWidth)
        let committedWidth = storedWidth > 0
            ? storedWidth
            : PanelLayoutGeometry.inspectorDockedColumnWidth(for: availableWidth)
        let candidate = isResizingRightRail ? (rightRailTransientWidth ?? committedWidth) : committedWidth
        return clampedRightRailWidth(candidate, availableWidth: availableWidth)
    }

    private func clampedRightRailWidth(_ width: CGFloat, availableWidth: CGFloat) -> CGFloat {
        PanelLayoutGeometry.inspectorResizableColumnWidth(
            width,
            detailAreaWidth: availableWidth,
            minimumDetailWidth: Self.contentMinWidth
        )
    }

    private func storeRightRailWidth(_ width: CGFloat, availableWidth: CGFloat) {
        rightRailStoredWidth = Double(clampedRightRailWidth(width, availableWidth: availableWidth))
    }

    private func rightRailResizeHandle(availableWidth: CGFloat) -> some View {
        ShelfResizeHandle(
            helpText: "Drag to resize the Workspace Context panel",
            onChanged: { translation in
                if rightRailDragStartWidth == nil || !isResizingRightRail {
                    isResizingRightRail = true
                    rightRailDragStartWidth = rightRailWidth(availableWidth: availableWidth)
                }
                guard let rightRailDragStartWidth else { return }
                let proposedWidth = rightRailDragStartWidth - translation.width
                let next = clampedRightRailWidth(proposedWidth, availableWidth: availableWidth)
                var transaction = Transaction(animation: nil)
                transaction.disablesAnimations = true
                withTransaction(transaction) {
                    rightRailTransientWidth = next
                }
            },
            onEnded: {
                if let rightRailTransientWidth {
                    storeRightRailWidth(rightRailTransientWidth, availableWidth: availableWidth)
                }
                rightRailDragStartWidth = nil
                rightRailTransientWidth = nil
                isResizingRightRail = false
            }
        )
    }

    private var inspectorOverlayScrim: some View {
        Color.black.opacity(0.08)
            .ignoresSafeArea(.all, edges: .top)
            .contentShape(Rectangle())
            .onTapGesture {
                isRightRailPresented = false
            }
            .accessibilityHidden(true)
    }

    private var panelAnimation: Animation? {
        AstraMotion.rightPanel(reduceMotion: reduceMotion)
    }

    private var panelSlideTransition: AnyTransition {
        reduceMotion ? .identity : .move(edge: .trailing)
    }

    private func shelfPanel(
        for item: WorkspaceCanvasItem,
        width: CGFloat,
        availableWidth: CGFloat
    ) -> some View {
        let isResizing = resizingShelfItem == item
        return ZStack {
            canvasContent(for: item)
                .id(item)
        }
        .frame(width: width)
        .frame(maxHeight: .infinity)
        // Keep the shelf fill below the titlebar so toolbar commands sit on window chrome.
        .background(Stanford.canvasBackground)
        .overlay(alignment: .leading) {
            ZStack(alignment: .leading) {
                // The panel is the single owner of its leading edge: one line, one color,
                // running up through the titlebar so it never changes where the toolbar starts.
                Rectangle()
                    .fill(isResizing ? Stanford.lagunita.opacity(0.95) : Stanford.separator)
                    .frame(width: isResizing ? 3 : 1)
                    .ignoresSafeArea(.container, edges: .top)
                    .allowsHitTesting(false)

                shelfResizeHandle(for: item, availableWidth: availableWidth)
            }
        }
    }

    private func committedShelfWidth(for item: WorkspaceCanvasItem, availableWidth: CGFloat) -> CGFloat {
        let storedWidth: CGFloat
        switch item {
        case .plan:
            storedWidth = CGFloat(planShelfStoredWidth)
        case .markdown:
            storedWidth = CGFloat(markdownShelfStoredWidth)
        case .browser:
            storedWidth = CGFloat(browserShelfStoredWidth)
        case .query:
            storedWidth = CGFloat(queryShelfStoredWidth)
        case .appPreview:
            storedWidth = CGFloat(appPreviewShelfStoredWidth)
        }
        return clampedShelfWidth(storedWidth, for: item, availableWidth: availableWidth)
    }

    private func shelfWidth(for item: WorkspaceCanvasItem, availableWidth: CGFloat) -> CGFloat {
        let storedWidth = committedShelfWidth(for: item, availableWidth: availableWidth)
        let candidate = resizingShelfItem == item ? (shelfTransientWidth ?? storedWidth) : storedWidth
        return clampedShelfWidth(candidate, for: item, availableWidth: availableWidth)
    }

    private func clampedShelfWidth(_ width: CGFloat, for item: WorkspaceCanvasItem, availableWidth: CGFloat) -> CGFloat {
        PanelLayoutGeometry.clampedShelfWidth(
            width,
            shelfMinWidth: item.minWidth,
            shelfMaxWidth: item.maxWidth,
            minimumDetailWidth: minimumDetailWidth(for: item),
            availableWidth: availableWidth
        )
    }

    private func minimumDetailWidth(for item: WorkspaceCanvasItem) -> CGFloat {
        item == .browser ? 520 : 420
    }

    private func storeShelfWidth(_ width: CGFloat, for item: WorkspaceCanvasItem, availableWidth: CGFloat) {
        let clampedWidth = clampedShelfWidth(width, for: item, availableWidth: availableWidth)
        switch item {
        case .plan:
            planShelfStoredWidth = Double(clampedWidth)
        case .markdown:
            markdownShelfStoredWidth = Double(clampedWidth)
        case .browser:
            browserShelfStoredWidth = Double(clampedWidth)
        case .query:
            queryShelfStoredWidth = Double(clampedWidth)
        case .appPreview:
            appPreviewShelfStoredWidth = Double(clampedWidth)
        }
    }

    private func shelfResizeHandle(for item: WorkspaceCanvasItem, availableWidth: CGFloat) -> some View {
        ShelfResizeHandle(
            helpText: "Drag to resize the \(item.title) Shelf",
            onChanged: { translation in
                if shelfDragStartWidth == nil || resizingShelfItem != item {
                    resizingShelfItem = item
                    shelfDragStartWidth = shelfWidth(for: item, availableWidth: availableWidth)
                    shelfDragShouldDismiss = false
                }
                guard let shelfDragStartWidth else { return }
                let proposedWidth = shelfDragStartWidth - translation.width
                let next = clampedShelfWidth(proposedWidth, for: item, availableWidth: availableWidth)
                let shouldDismiss = item.closesWhenDraggedBelowMinimum
                    && PanelLayoutGeometry.shouldDismissShelfResize(
                        proposedWidth: proposedWidth,
                        shelfMinWidth: item.minWidth
                    )
                // Bypass any ambient .animation modifier so the panel tracks the cursor 1:1.
                var transaction = Transaction(animation: nil)
                transaction.disablesAnimations = true
                withTransaction(transaction) {
                    shelfTransientWidth = next
                    shelfDragShouldDismiss = shouldDismiss
                }
            },
            onEnded: {
                let shouldDismiss = resizingShelfItem == item && shelfDragShouldDismiss
                if let shelfTransientWidth, !shouldDismiss {
                    storeShelfWidth(shelfTransientWidth, for: item, availableWidth: availableWidth)
                }
                shelfDragStartWidth = nil
                shelfTransientWidth = nil
                shelfDragShouldDismiss = false
                resizingShelfItem = nil
                if shouldDismiss {
                    activeCanvasItem = nil
                }
            }
        )
    }

    private var detailContent: some View {
        ContentDetailContentView(
            selectedTask: selectedTask,
            taskOpenResponsivenessScope: taskOpenResponsivenessScope,
            effectiveWorkspace: effectiveWorkspace,
            detailPresentation: detailPresentation,
            shellPages: shellPages,
            taskQueue: taskQueue,
            sshReloadTrigger: sshReloadTrigger,
            isPlanCanvasVisible: isPlanCanvasVisible,
            onQuickRun: onQuickRun,
            onTaskCreated: onTaskCreated,
            onAddSSHConnection: onAddSSHConnection,
            onManageSkills: onManageSkills,
            onRunTask: onRunTask,
            onCancelTask: onCancelTask,
            onRetryTask: onRetryTask,
            onResumeTask: onResumeTask,
            onApproveTask: onApproveTask,
            onOpenPlan: onOpenPlan,
            onToggleDone: onToggleDone,
            onMoveToDraft: onMoveToDraft,
            onForkTask: onForkTask,
            onCreateTask: onCreateTask,
            onOpenWorkspaceApp: onOpenWorkspaceApp,
            onOpenTask: onOpenTask,
            onDeleteTask: onDeleteTask,
            onSetDoneState: onSetDoneState,
            onSetManyDone: onSetManyDone,
            onRunQueue: onRunQueue,
            onConfigure: onConfigure,
            onNewSchedule: onNewSchedule,
            onEditSchedule: onEditSchedule,
            onManageCapabilities: onManageCapabilities,
            onCreateWorkspace: onCreateWorkspace,
            onImportWorkspace: onImportWorkspace,
            onOpenGeneratedFile: onOpenGeneratedFile,
            canOpenGeneratedFileInShelf: canOpenGeneratedFileInShelf,
            studioSession: studioSession,
            onStartWorkspaceAppStudio: onStartWorkspaceAppStudio,
            onStartMCPInstallReview: onStartMCPInstallReview,
            onReportProblem: onReportProblem,
            onPublishApp: onPublishApp,
            onDraftChanged: onDraftChanged,
            onCancelStudio: onCancelStudio
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private func canvasContent(for item: WorkspaceCanvasItem) -> some View {
        switch item {
        case .plan:
            WorkspaceCanvasPanelView(
                selectedTask: selectedTask,
                isPresented: canvasPresentedBinding(for: .plan)
            )
        case .markdown:
            ShelfMarkdownPanelView(
                session: markdownSession,
                fileIndex: markdownFileIndex,
                isPinnedToTask: $isMarkdownPinnedToTask,
                workspace: effectiveWorkspace,
                task: selectedTask,
                onOpenGeneratedFile: onOpenGeneratedFile,
                responsivenessScope: filesShelfResponsivenessScope
            )
        case .browser:
            ShelfBrowserPanelView(
                session: browserSession,
                isPresented: canvasPresentedBinding(for: .browser),
                isPinnedToTask: $isBrowserPinnedToTask
            )
        case .query:
            ShelfQueryPanelView(
                session: querySession,
                workspace: effectiveWorkspace,
                task: selectedTask,
                utilityRuntime: queryUtilityRuntime,
                isPresented: canvasPresentedBinding(for: .query)
            )
        case .appPreview:
            ShelfWorkspaceAppPreviewView(
                session: studioSession,
                workspace: effectiveWorkspace
            )
        }
    }

    private func canvasPresentedBinding(for item: WorkspaceCanvasItem) -> Binding<Bool> {
        Binding(
            get: { activeCanvasItem == item },
            set: { isPresented in
                if !isPresented {
                    activeCanvasItem = nil
                } else if activeCanvasItem == nil {
                    activeCanvasItem = item
                }
            }
        )
    }
}

private struct ContentDetailContentView: View {
    let selectedTask: AgentTask?
    let taskOpenResponsivenessScope: UUID
    let effectiveWorkspace: Workspace?
    let detailPresentation: ContentDetailPresentation
    let shellPages: WorkspaceShellPages?
    let taskQueue: TaskQueue
    let sshReloadTrigger: Int
    let isPlanCanvasVisible: Bool
    let onQuickRun: (AgentTask) -> Void
    let onTaskCreated: (AgentTask) -> Void
    let onAddSSHConnection: () -> Void
    let onManageSkills: () -> Void
    let onRunTask: (AgentTask) -> Void
    let onCancelTask: (AgentTask) -> Void
    let onRetryTask: (AgentTask) -> Void
    let onResumeTask: (AgentTask) -> Void
    let onApproveTask: (AgentTask) -> Void
    let onOpenPlan: (AgentTask) -> Void
    let onToggleDone: (AgentTask) -> Void
    let onMoveToDraft: (AgentTask) -> Void
    let onForkTask: (AgentTask) -> Void
    let onCreateTask: () -> Void
    var onOpenWorkspaceApp: ((WorkspaceApp) -> Void)?
    let onOpenTask: (AgentTask) -> Void
    let onDeleteTask: (AgentTask) -> Void
    let onSetDoneState: (AgentTask, Bool) -> Void
    let onSetManyDone: ([AgentTask], Bool) -> [AgentTask]
    let onRunQueue: () -> Void
    let onConfigure: () -> Void
    let onNewSchedule: () -> Void
    let onEditSchedule: (TaskSchedule) -> Void
    let onManageCapabilities: () -> Void
    let onCreateWorkspace: () -> Void
    let onImportWorkspace: () -> Void
    let onOpenGeneratedFile: (String) -> Void
    let canOpenGeneratedFileInShelf: (TaskGeneratedFileShelfDestination?) -> Bool
    @ObservedObject var studioSession: WorkspaceAppStudioSession
    let onStartWorkspaceAppStudio: (String?) -> Void
    let onStartMCPInstallReview: (MCPInstallChatRequest) -> Void
    let onReportProblem: (
        AgentTask, FeedbackReportPrefill, UUID?, RuntimeFeedbackPersistedEvidence?, Date?
    ) -> Void
    let onPublishApp: (_ seedSampleData: Bool) -> Void
    let onDraftChanged: () -> Void
    let onCancelStudio: () -> Void
    @Environment(\.isWorkspaceArchived) private var isWorkspaceArchived

    var body: some View {
        switch detailPresentation {
        case .draftTask where isWorkspaceArchived:
            if let task = selectedTask { WorkspaceArchivedDraft(task: task).id(task.persistentModelID) }
        case .draftTask:
            if let task = selectedTask, task.isLive {
                let drafts = shellPages?.composerDrafts, draftID = task.id
                ChatPanelView(
                    taskQueue: taskQueue,
                    workspace: task.workspace ?? effectiveWorkspace,
                    sshReloadTrigger: sshReloadTrigger,
                    draftToLoad: task,
                    onQuickRun: { drafts?.textWasSent(from: draftID); onQuickRun($0) },
                    onTaskCreated: { drafts?.textWasSent(from: draftID); onTaskCreated($0) },
                    onAddSSHConnection: onAddSSHConnection,
                    onManageSkills: onManageSkills,
                    isPlanCanvasVisible: isPlanCanvasVisible,
                    onOpenPlan: onOpenPlan,
                    onStartWorkspaceAppStudio: onStartWorkspaceAppStudio,
                    onStartMCPInstallReview: onStartMCPInstallReview,
                    unsentDraft: drafts.map { WorkspaceComposerDraftSlot(store: $0, ownerID: draftID) }
                )
                .id(task.persistentModelID)
            }
        case .existingTask:
            if let task = selectedTask {
                TaskMainView(
                    task: task,
                    taskOpenResponsivenessScope: taskOpenResponsivenessScope,
                    taskQueue: taskQueue,
                    onRunTask: onRunTask,
                    onCancelTask: onCancelTask,
                    onRetryTask: onRetryTask,
                    onResumeTask: onResumeTask,
                    onApproveTask: onApproveTask,
                    onOpenPlan: onOpenPlan,
                    isPlanCanvasVisible: isPlanCanvasVisible,
                    onToggleDone: onToggleDone,
                    sshReloadTrigger: sshReloadTrigger,
                    onMoveToDraft: onMoveToDraft,
                    onManageSkills: onManageSkills,
                    onForkTask: onForkTask,
                    onOpenGeneratedFile: onOpenGeneratedFile,
                    canOpenGeneratedFileInShelf: canOpenGeneratedFileInShelf,
                    onStartMCPInstallReview: onStartMCPInstallReview,
                    onReportProblem: { prefill, runID, evidence, failureOccurredAt in
                        onReportProblem(task, prefill, runID, evidence, failureOccurredAt)
                    }
                )
                .id(task.persistentModelID)
            }
        case .newTaskComposer:
            ChatPanelView(
                taskQueue: taskQueue,
                workspace: effectiveWorkspace,
                sshReloadTrigger: sshReloadTrigger,
                onQuickRun: onQuickRun,
                onTaskCreated: onTaskCreated,
                onAddSSHConnection: onAddSSHConnection,
                onManageSkills: onManageSkills,
                isPlanCanvasVisible: isPlanCanvasVisible,
                onOpenPlan: onOpenPlan,
                onStartWorkspaceAppStudio: onStartWorkspaceAppStudio,
                onStartMCPInstallReview: onStartMCPInstallReview
            )
        case .workspaceHome:
            if let workspace = effectiveWorkspace, let shellPages {
                WorkspaceShellPage(
                    pages: shellPages,
                    workspace: workspace,
                    taskQueue: taskQueue,
                    sshReloadTrigger: sshReloadTrigger,
                    isPlanCanvasVisible: isPlanCanvasVisible,
                    onOpenTask: onOpenTask,
                    onDeleteTask: onDeleteTask,
                    onSetDoneState: onSetDoneState,
                    onSetManyDone: onSetManyDone,
                    onQuickRun: onQuickRun,
                    onTaskCreated: onTaskCreated,
                    onAddSSHConnection: onAddSSHConnection,
                    onManageSkills: onManageSkills,
                    onOpenPlan: onOpenPlan,
                    onStartWorkspaceAppStudio: onStartWorkspaceAppStudio,
                    onStartMCPInstallReview: onStartMCPInstallReview,
                    onConfigure: onConfigure,
                    onManageCapabilities: onManageCapabilities,
                    onOpenWorkspaceApp: onOpenWorkspaceApp
                )
            } else if let workspace = effectiveWorkspace {
                WorkspaceHomeContainerView(
                    workspace: workspace,
                    taskQueue: taskQueue,
                    onCreateTask: onCreateTask,
                    onOpenTask: onOpenTask,
                    onDeleteTask: onDeleteTask,
                    onSetDoneState: onSetDoneState,
                    onRunQueue: onRunQueue,
                    onConfigure: onConfigure,
                    onNewSchedule: onNewSchedule,
                    onEditSchedule: onEditSchedule,
                    onManageCapabilities: onManageCapabilities,
                    onOpenWorkspaceApp: onOpenWorkspaceApp,
                    onAddSSHConnection: onAddSSHConnection,
                    sshReloadTrigger: sshReloadTrigger
                )
            }
        case .workspaceApp:
            EmptyView()
        case .workspaceAppStudio:
            if let workspace = effectiveWorkspace {
                WorkspaceAppStudioChatView(
                    session: studioSession,
                    workspace: workspace,
                    enabledPackIDs: WorkspaceAppStudioTemplatePackLoadingSource(workspace: workspace).enabledPackIDs,
                    onPublish: onPublishApp,
                    onDraftChanged: onDraftChanged,
                    onCancel: onCancelStudio
                )
            }
        case .noWorkspace:
            WorkspaceEmptyStateView(
                onCreateWorkspace: onCreateWorkspace,
                onImportWorkspace: onImportWorkspace
            )
        }
    }
}

struct WorkspaceSetupForm: View {
    @Environment(\.preflightCache) var preflightCache
    @Environment(\.scenePhase) private var scenePhase
    @Binding var draft: NewWorkspaceDraft
    @Query(sort: \Workspace.name) private var capabilitySetupSourceWorkspaces: [Workspace]
    /// Unfiltered: `copyableCapabilitySetupKey` has to see workspace-owned edits.
    @Query private var allConnectors: [Connector]
    let rootPath: String
    let mode: WorkspaceSetupFormMode
    /// The other workspaces, for the field "Letters and color". Nil hides it.
    let tileNeighbors: [Workspace]?
    @Binding var validationIssues: [String]
    @Binding var validationWarnings: [String]
    var onSubmit: (() -> Void)?

    @FocusState private var focusedField: Field?
    @AppStorage(AppStorageKeys.claudeVertexProjectID) var claudeVertexProjectID = ""
    @AppStorage(AppStorageKeys.claudeVertexRegion) var claudeVertexRegion = ""
    @State private var isCapabilitiesExpanded: Bool
    @State var capabilityPreflightStatuses: [String: [String: HealthStatus]] = [:]
    @State var probingCapabilityPackageIDs: Set<String> = []
    @State var capabilityValidationStates: [String: WorkspaceCapabilityValidationState] = [:]
    @State var capabilityValidationSignatures: [String: String] = [:]
    @State var copiedCapabilitySetup: CapabilitySetupCopySummary?
    @State private var copyableCapabilitySetups: [CopyableCapabilitySetup] = []

    private enum Field {
        case name
        case guidance
    }

    init(
        draft: Binding<NewWorkspaceDraft>,
        rootPath: String,
        mode: WorkspaceSetupFormMode,
        tileNeighbors: [Workspace]? = nil,
        validationIssues: Binding<[String]>,
        validationWarnings: Binding<[String]> = .constant([]),
        onSubmit: (() -> Void)? = nil
    ) {
        self._draft = draft
        self.rootPath = rootPath
        self.mode = mode
        self.tileNeighbors = tileNeighbors
        self._validationIssues = validationIssues
        self._validationWarnings = validationWarnings
        self.onSubmit = onSubmit
        self._isCapabilitiesExpanded = State(initialValue: mode.presentation.expandsCapabilitiesInitially)
    }

    private var displayedRootPath: String {
        (rootPath as NSString).abbreviatingWithTildeInPath
    }

    var presentation: WorkspaceCreationPresentation {
        mode.presentation
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            if presentation.showsWorkspacePrimer {
                WorkspaceConceptPrimer()
            }

            VStack(alignment: .leading, spacing: 7) {
                Text("Workspace name")
                    .font(Stanford.caption(13).weight(.semibold))
                    .foregroundStyle(Stanford.black)

                TextField(presentation.namePlaceholder, text: $draft.name)
                    .textFieldStyle(.plain)
                    .font(Stanford.body(15))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                    .background(Stanford.cardBackground)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .stroke(focusedField == .name ? Stanford.focusRing : Stanford.borderRest, lineWidth: 1)
                    )
                    .focused($focusedField, equals: .name)
                    .accessibilityLabel("Workspace name")
                    .onSubmit {
                        onSubmit?()
                    }
            }

            if let tileNeighbors {
                NewWorkspaceTileField(draft: $draft, others: tileNeighbors) { onSubmit?() }
            }

            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "text.alignleft")
                        .font(Stanford.ui(12, weight: .medium))
                        .foregroundStyle(Stanford.lagunita)
                    Text("Workspace guidance")
                        .font(Stanford.caption(13).weight(.semibold))
                        .foregroundStyle(Stanford.black)
                    Text("Optional")
                        .font(Stanford.caption(11).weight(.medium))
                        .foregroundStyle(Stanford.coolGrey)
                }

                Text(presentation.guidanceDescription)
                    .font(Stanford.body(13))
                    .foregroundStyle(Stanford.coolGrey)
                    .fixedSize(horizontal: false, vertical: true)

                ZStack(alignment: .topLeading) {
                    TextEditor(text: $draft.instructions)
                        .font(Stanford.body(14))
                        .scrollContentBackground(.hidden)
                        .padding(8)
                        .frame(minHeight: 86)
                        .background(Stanford.cardBackground)
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .stroke(focusedField == .guidance ? Stanford.focusRing : Stanford.borderRest, lineWidth: 1)
                        )
                        .focused($focusedField, equals: .guidance)
                        .accessibilityLabel("Workspace guidance")
                        .accessibilityHint(presentation.guidanceDescription)

                    if draft.instructions.isEmpty {
                        Text(presentation.guidancePlaceholder)
                            .font(Stanford.body(14))
                            .foregroundStyle(Stanford.coolGrey.opacity(0.62))
                            .padding(.horizontal, 14)
                            .padding(.vertical, 15)
                            .allowsHitTesting(false)
                    }
                }
            }

            capabilitiesSection

            HStack(spacing: 7) {
                Image(systemName: "folder")
                    .font(Stanford.ui(11, weight: .medium))
                    .foregroundStyle(Stanford.coolGrey)
                Text("Folder will be created in \(displayedRootPath)")
                    .font(Stanford.caption(12))
                    .foregroundStyle(Stanford.coolGrey)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
        .onAppear {
            focusedField = .name
            applyCapabilityDefaults()
            syncCapabilityValidationSignatures()
            refreshValidationIssues()
            Task {
                await probeCapabilityPrerequisites(forceRefresh: false)
                refreshValidationIssues()
            }
        }
        .onChange(of: scenePhase) {
            guard scenePhase == .active else { return }
            Task {
                await probeCapabilityPrerequisites(forceRefresh: true)
                refreshValidationIssues()
            }
        }
        .onChange(of: draft) {
            invalidateChangedCapabilityValidations()
            refreshValidationIssues()
        }
        .onChange(of: capabilityPreflightStatuses) {
            refreshValidationIssues()
        }
        .onChange(of: probingCapabilityPackageIDs) {
            refreshValidationIssues()
        }
        .onChange(of: capabilityValidationStates) {
            refreshValidationIssues()
        }
        // Keyed rather than bare `.task`, so the sweep re-runs when the source
        // workspaces or global connectors actually change — and, because the
        // key is "collapsed" while the section is shut, is never paid at all by
        // a user who does not open Capabilities. It deliberately does not
        // depend on `draft`: typing a workspace name changes nothing this list
        // is derived from.
        .task(id: copyableCapabilitySetupKey) {
            recomputeCopyableCapabilitySetups()
        }
    }

    private var capabilitiesSection: some View {
        DisclosureGroup(isExpanded: $isCapabilitiesExpanded) {
            VStack(alignment: .leading, spacing: 10) {
                Text(presentation.capabilitiesExpandedDescription)
                    .font(Stanford.caption(11))
                    .foregroundStyle(Stanford.coolGrey)
                    .fixedSize(horizontal: false, vertical: true)

                if hasAvailableCapabilityDefaults {
                    availableCapabilityShortcut
                }

                if !copyableCapabilitySetups.isEmpty {
                    copyCapabilitySetupShortcut
                }

                ForEach(OnboardingCapabilitySetup.configurableOptions) { option in
                    workspaceCapabilityRow(option)
                }
            }
            .padding(.top, 10)
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "puzzlepiece.extension.fill")
                    .font(Stanford.ui(12, weight: .medium))
                    .foregroundStyle(Stanford.lagunita)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(presentation.capabilitiesTitle)
                            .font(Stanford.caption(13).weight(.semibold))
                            .foregroundStyle(Stanford.black)
                        Text("Optional")
                            .font(Stanford.caption(11).weight(.medium))
                            .foregroundStyle(Stanford.coolGrey)
                    }
                    Text(selectedCapabilitySummary)
                        .font(Stanford.caption(11))
                        .foregroundStyle(Stanford.coolGrey)
                        .lineLimit(1)
                }
                Spacer()
            }
        }
        .padding(12)
        .background(Stanford.cardBackground)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(Stanford.borderRest, lineWidth: 1)
        )
    }

    private var copyCapabilitySetupShortcut: some View {
        // `.top` (not `.firstTextBaseline`): a baseline-aligned HStack that can hold selectable
        // `Text` live-locks SwiftUI's layout engine. Keep `.top`. See MarkdownTextView in TaskMainView.
        HStack(alignment: .top, spacing: 7) {
            Image(systemName: copiedCapabilitySetup == nil ? "square.on.square" : "checkmark.circle.fill")
                .font(Stanford.ui(10, weight: .medium))
                .foregroundStyle(copiedCapabilitySetup == nil ? Stanford.lagunita : Stanford.paloAltoGreen)
                .frame(width: 14)
            Text(copyCapabilitySetupText)
                .font(Stanford.caption(11))
                .foregroundStyle(Stanford.coolGrey)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer()
            Menu {
                ForEach(copyableCapabilitySetups) { setup in
                    Button(setup.menuTitle) {
                        copyCapabilitySetup(from: setup)
                    }
                }
            } label: {
                Label("Copy From", systemImage: "arrow.down.doc")
                    .font(Stanford.caption(11).weight(.medium))
            }
            .menuStyle(.button)
            .fixedSize()
        }
        .padding(.horizontal, 2)
        .padding(.top, 1)
    }

    /// Cheap key describing when the copy-from list could have changed. Unlike
    /// `recomputeCopyableCapabilitySetups`, this *is* evaluated on every body
    /// pass, so it must stay free of relationship traversal and Keychain reads.
    private var copyableCapabilitySetupKey: String {
        guard isCapabilitiesExpanded else { return "collapsed" }
        return CopyableCapabilitySetupResolver.key(
            sources: capabilitySetupSourceWorkspaces,
            connectors: allConnectors
        )
    }

    @MainActor
    private func recomputeCopyableCapabilitySetups() {
        guard isCapabilitiesExpanded else {
            copyableCapabilitySetups = []
            return
        }
        copyableCapabilitySetups = CopyableCapabilitySetupResolver.resolve(
            sources: capabilitySetupSourceWorkspaces,
            connectors: allConnectors
        )
    }

    private var copyCapabilitySetupText: String {
        guard let copiedCapabilitySetup else {
            return "Reuse setup from another workspace"
        }
        let label = copiedCapabilitySetup.packageCount == 1 ? "1 capability" : "\(copiedCapabilitySetup.packageCount) capabilities"
        return "Copied \(label) from \(copiedCapabilitySetup.sourceWorkspaceName)"
    }

    private func copyCapabilitySetup(from setup: CopyableCapabilitySetup) {
        let summary = setup.summary
        guard !summary.selectedPackageIDs.isEmpty, !summary.inputsByPackageID.isEmpty else { return }

        draft.selectedCapabilityIDs = summary.selectedPackageIDs
        draft.capabilityConfiguration = OnboardingCapabilityConfiguration()
        draft.capabilityConfiguration.applyCopiedInputs(summary.inputsByPackageID)
        copiedCapabilitySetup = summary
        syncCapabilityValidationSignatures()
        refreshValidationIssues()
        Task {
            await probeCapabilityPrerequisites(forceRefresh: false)
            refreshValidationIssues()
        }
    }

    @MainActor
    func validateCapability(_ packageID: String) async {
        guard draft.selectedCapabilityIDs.contains(packageID),
              capabilityIssue(for: packageID) == nil else {
            refreshValidationIssues()
            return
        }

        let signature = capabilityValidationSignature(for: packageID)
        capabilityValidationSignatures[packageID] = signature
        capabilityValidationStates[packageID] = .checking
        refreshValidationIssues()

        let traceID = WorkspaceCapabilityValidationTelemetry.makeTraceID()
        WorkspaceCapabilityValidationTelemetry.started(packageID: packageID, traceID: traceID)

        let result = await runCapabilityValidation(for: packageID, traceID: traceID)
        guard capabilityValidationSignature(for: packageID) == signature else {
            capabilityValidationStates[packageID] = .unchecked
            refreshValidationIssues()
            WorkspaceCapabilityValidationTelemetry.superseded(packageID: packageID, traceID: traceID)
            return
        }

        capabilityValidationStates[packageID] = result
        refreshValidationIssues()
        WorkspaceCapabilityValidationTelemetry.finished(
            packageID: packageID,
            traceID: traceID,
            state: result,
            credentials: validationCredentials(for: packageID)
        )
    }

    private func validationCredentials(for packageID: String) -> [String: String] {
        WorkspaceCapabilityConnectorValidation.draftCredentials(
            packageID: packageID,
            configuration: draft.capabilityConfiguration
        )
    }

    private func runCapabilityValidation(
        for packageID: String,
        traceID: String
    ) async -> WorkspaceCapabilityValidationState {
        switch packageID {
        case OnboardingCapabilitySetup.githubPackageID:
            await probeCapabilityPrerequisites(for: packageID, forceRefresh: true)
            if let issue = capabilityPrerequisiteIssue(for: packageID) {
                return .failed(issue)
            }
            return .ready("GitHub CLI is installed and authenticated.")
        case OnboardingCapabilitySetup.gcloudPackageID:
            await probeCapabilityPrerequisites(for: packageID, forceRefresh: true)
            if let issue = capabilityPrerequisiteIssue(for: packageID) {
                return .failed(issue)
            }
            return await validateGCloudProject()
        case OnboardingCapabilitySetup.jiraPackageID:
            return await WorkspaceCapabilityConnectorValidation.validate(
                packageID: packageID,
                connector: WorkspaceCapabilityConnectorValidation
                    .jiraConnector(configuration: draft.capabilityConfiguration),
                credentials: validationCredentials(for: packageID),
                source: mode.validationSource,
                traceID: traceID
            )
        case OnboardingCapabilitySetup.redcapPackageID:
            return await WorkspaceCapabilityConnectorValidation.validate(
                packageID: packageID,
                connector: WorkspaceCapabilityConnectorValidation
                    .redcapConnector(configuration: draft.capabilityConfiguration),
                credentials: validationCredentials(for: packageID),
                source: mode.validationSource,
                traceID: traceID
            )
        default:
            return .ready("No connection test is required for this capability.")
        }
    }
}
