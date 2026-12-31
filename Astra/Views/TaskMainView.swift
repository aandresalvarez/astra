import SwiftUI
import SwiftData
import UniformTypeIdentifiers
import ASTRACore
import ASTRAModels
import ASTRAPersistence
private struct TaskScopedStatusMessage: Equatable {
    let taskID: UUID
    let text: String
}
private struct ScheduleSourceContext {
    let taskID: UUID
    let title: String
    let goal: String
    let runtimeID: String
    let model: String
    let reasoningEffort: String?
    let tokenBudget: Int
    let conversationContext: String
}
// ChatBottomPositionPreferenceKey lives in ChatScrollSupport.swift, shared with
// ChatPanelView. ChatTopPositionPreferenceKey stays private here — it drives this
// view's older-runs window expansion, which has no analogue in ChatPanelView.
private struct ChatTopPositionPreferenceKey: PreferenceKey {
    static var defaultValue: CGFloat = -.infinity
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = nextValue()
    }
}
private enum RunNoticeProminence {
    case actionable
    case detail
}
/// Streaming agent text rendered through the shared markdown block pipeline so
/// headings, lists, and code style while the run is live instead of popping in
/// at completion. Isolated into its own `View` so SwiftUI can diff this subtree
/// independently from the rest of the agent bubble — the bubble re-evaluates
/// often as bucketed snapshot updates flow in, but only this view's body
/// actually depends on `displayText`. Suggestion chips stay disabled until the
/// turn completes.
private struct StreamingAgentTextView: View {
    let displayText: String
    var body: some View {
        MarkdownTextView(
            text: displayText,
            isSelectable: TaskAnswerTextSelectionPolicy.liveAnswerTextIsSelectable
        )
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Completed agent markdown body. Equatable on its inputs so SwiftUI skips the
/// expensive `MarkdownTextView` parse when neither the text nor the callback
/// identity has changed.
private struct CompletedAgentMarkdownView: View, Equatable {
    let displayText: String
    let onSuggestedNextStep: ((String) -> Void)?

    var body: some View {
        MarkdownTextView(
            text: displayText,
            maxContentWidth: Stanford.chatParagraphMaxWidth,
            onSuggestedNextStep: onSuggestedNextStep,
            isSelectable: TaskAnswerTextSelectionPolicy.completedAnswerMarkdownIsSelectable
        )
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    static func == (lhs: CompletedAgentMarkdownView, rhs: CompletedAgentMarkdownView) -> Bool {
        lhs.displayText == rhs.displayText
            && ((lhs.onSuggestedNextStep == nil) == (rhs.onSuggestedNextStep == nil))
    }
}

/// Leaf observer that watches the task's live thread/generated-file triggers in
/// isolation. Building `TaskThreadSnapshotTrigger`/`TaskGeneratedFilesTrigger`
/// reads the live `task.runs[].output` (an O(output-length) walk) — doing that
/// here, in a trivial `Color.clear`, rather than inside `TaskMainView.body`
/// keeps the large body from re-evaluating (and re-walking output) on every
/// streamed token. The triggers' `==` is already coarse (1 KB bucket), so the
/// callbacks still fire at snapshot granularity. See the UI responsiveness
/// audit (Cluster 1).
///
/// Unified main view: compact status bar + chat-style activity thread + composer
struct TaskMainView: View {
    private static let viewUpdateDeferralNanoseconds: UInt64 = 1_000_000

    let task: AgentTask
    let taskOpenResponsivenessScope: UUID
    var taskQueue: TaskQueue?
    var onRunTask: ((AgentTask) -> Void)?
    var onCancelTask: ((AgentTask) -> Void)?
    var onRetryTask: ((AgentTask) -> Void)?
    var onResumeTask: ((AgentTask) -> Void)?
    var onApproveTask: ((AgentTask) -> Void)?
    var onOpenPlan: ((AgentTask) -> Void)?
    var isPlanCanvasVisible = false
    var onToggleDone: ((AgentTask) -> Void)?
    var sshReloadTrigger: Int = 0

    @Environment(\.modelContext) var modelContext
    @Environment(\.usesWorkspaceShell) private var usesWorkspaceShell
    @Environment(\.capabilityAttention) private var capabilityAttention
    /// The conversation can then be read, and nothing in it starts or changes work.
    @Environment(\.isWorkspaceArchived) private var isWorkspaceArchived
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.taskChatUnobscuredWidth) private var taskChatUnobscuredWidth
    /// Typed text, slash selection and eligibility verdict. Not `@State`
    /// values: a keystroke must not re-run this `body`, which builds the
    /// non-lazy transcript. Read it in `body` only through a
    /// `TaskComposerTextReader`; see `TaskComposerDraft`.
    @State var composerDraft = TaskComposerDraft()
    /// A plain reference, not observed here: only the quote button redraws
    /// when the selection changes.
    @State private var conversationSelection = ConversationSelection()
    // Read by `runtimeEligibilityPreviewRequest` in RuntimeEligibilityPreviewModifier.swift.
    @State var attachedFiles: [String] = []
    @State private var isDragOver = false
    @State private var showDiffsSheet = false
    @State private var showContextPreview = false
    @State private var showCheckpointBrowser = false
    @State private var runActivityDisclosureState = RunActivityDisclosureState()
    @State private var expandedRunNetworkDetails: Set<UUID> = []
    @State private var expandedRunPolicyManifests: Set<UUID> = []
    @State private var expandedRunNotices: Set<UUID> = []
    @State private var showScheduleEditor = false
    @State private var scheduleCreationTaskID: UUID?
    @State private var scheduleStatusMessage: TaskScopedStatusMessage?
    @State private var isShowingFilesPopover = false
    @State private var isShowingDiagnosticsPopover = false
    @State private var headerFileItemsCache: (scope: TaskAttachmentHistoryScope, items: [TaskFileItem])?
    /// Not `private`: refreshed from `TaskMainViewTaskFolderCaches.swift`.
    @State var diagnosticFileGroupsCache: [TaskDiagnosticFileGroup] = []
    @State var runFileChangeCountsCache = TaskRunVisibleFileChangeCounts()
    @State var generatedFilesRevision = 0
    /// Moves when the changed-file counts were judged against a task folder
    /// that has since moved off the legacy layout.
    @State var taskFolderRevision = 0
    /// Not `private`: refreshed from `TaskMainViewDecisionArtifacts.swift`.
    @State var decisionArtifactPathsCache: [String] = []
    /// Not `private`: refreshed from `TaskMainViewRecoveryJournal.swift`.
    @State var recoveryJournalProjection = RuntimeRecoveryPresentation.Projection()
    @State var decisionOutcomeProjection = TaskDecisionOutcomeRefresh.Projection()
    @State var decisionOutcomeSaveRevision = 0
    @State private var deliverableIntentMemo = TaskDeliverableIntentMemo()
    /// Not `private`: refreshed from `TaskMainViewMissionControl.swift`.
    @State var missionControlSnapshotCache = TaskMissionControlSnapshot.empty
    @State var missionControlStateRevision = 0
    @State private var isGeneratingRecap = false
    @State private var recapStatusMessage: String?
    @State private var showCopyConfirmation = false
    @State private var pasteMonitor: Any?
    @State var threadViewModel = TaskThreadViewModel()
    @State private var sshConnections: [SSHConnection] = []
    @State private var isChatAtBottom = true
    @State private var chatFollowLayout = TaskChatFollowLayoutState()
    @State private var hasUnseenChatActivity = false
    @State private var shouldScrollAfterUserMessage = false
    @State private var pendingInitialChatScrollTaskID: UUID?
    @State private var scrollRecoveryWatchdog = ChatScrollRecoveryWatchdog()
    @State private var isExpandingWindow = false
    @State private var expansionAnchorItemID: String?
    @State private var runtimeHealthNow = Date()
    @State private var lastLoggedRuntimeHealthSignature: String?
    @State private var isPlanMode = false
    @State private var isPlanning = false
    @State private var isAgentPlanExpanded = false
    @State private var isTaskDecisionDetailsExpanded = false
    @State private var cachedPlanStateSnapshot = TaskPlanStateSnapshot.empty
    @State private var planEventRevision = 0
    @State private var pendingPlanStateRefreshTask: Task<Void, Never>?
    @State private var pendingVerificationPresentationRefreshTask: Task<Void, Never>?
    @State private var pendingContextStateRefreshTask: Task<Void, Never>?
    @State private var cachedVerificationRequest: TaskVerificationLoadRequest?
    @State private var cachedVerificationPresentation: TaskVerificationPresentation?
    @State var cachedForkSourceAvailabilityWarning: String?
    @State var cachedForkModeLabel: String?
    @State var cachedForkRepositorySummary: String?
    @State var cachedForkSharedWorktreeRoot: String?
    @State var pendingForkRequest: PendingTaskForkRequest?
    @State var forkCreationError: String?
    @State var isForkSourceVisible = false
    @State private var gitPublishProposal: GitPullRequestPublishProposal?
    @State private var githubReviewPublication = TaskGitHubReviewPublicationState()
    @State private var connectorMutationReview = TaskConnectorMutationReviewState()
    @State private var sensitiveDataSwitchPrompt = RuntimeSensitiveDataSwitchPrompt()
    @State private var isPreparingGitPublishProposal = false
    @State private var gitPublishPreparationError: String?
    @StateObject private var repairActionPresentation = TaskRepairActionPresentation()
    @FocusState private var isComposerFocused: Bool
    @AppStorage(AppStorageKeys.claudePath) private var claudePath = ""
    @AppStorage(AppStorageKeys.copilotPath) private var copilotPath = ""
    @AppStorage(AppStorageKeys.runtimeProviderSettingsRevision) private var runtimeProviderSettingsRevision = 0
    @AppStorage(AppStorageKeys.roleProfileRevision) private var roleProfileRevision = 0
    @AppStorage(AppStorageKeys.claudeProvider) private var claudeProviderRaw = ClaudeProvider.anthropic.rawValue
    @AppStorage(AppStorageKeys.claudeVertexProjectID) private var claudeVertexProjectID = ""
    @AppStorage(AppStorageKeys.claudeVertexRegion) private var claudeVertexRegion = ""
    @AppStorage(AppStorageKeys.claudeVertexOpusModel) private var claudeVertexOpusModel = ""
    @AppStorage(AppStorageKeys.claudeVertexSonnetModel) private var claudeVertexSonnetModel = ""
    @AppStorage(AppStorageKeys.claudeVertexHaikuModel) private var claudeVertexHaikuModel = ""
    @AppStorage(AppStorageKeys.claudeAvailableModels) private var claudeAvailableModels = ""
    @AppStorage(AppStorageKeys.copilotAvailableModels) private var copilotAvailableModels = ""
    @AppStorage(AppStorageKeys.runtimeModelCacheRevision) private var runtimeModelCacheRevision = 0
    @AppStorage(AppStorageKeys.skipPermissions) private var globalSkipPermissions = false
    @AppStorage(AppStorageKeys.defaultAgentPolicyLevel) private var defaultAgentPolicyLevelRaw = AgentPolicyLevel.review.rawValue
    @State var taskPolicyLevelRaw = AgentPolicyLevel.review.rawValue
    @State var taskSkipPermissions = false
    @State private var capabilitySnapshot = ComposerCapabilitySnapshot.empty
    @State var runtimeReadinessStates: [AgentRuntimeID: RuntimeReadinessState] = [:]
    var onMoveToDraft: ((AgentTask) -> Void)?
    var onManageSkills: (() -> Void)?
    var onForkTask: ((AgentTask) -> Void)?
    var onOpenGeneratedFile: ((String) -> Void)?
    var canOpenGeneratedFileInShelf: (TaskGeneratedFileShelfDestination?) -> Bool = { _ in true }
    var onStartMCPInstallReview: ((MCPInstallChatRequest) -> Void)?
    var onReportProblem: ((FeedbackReportPrefill, UUID?, RuntimeFeedbackPersistedEvidence?, Date?) -> Void)?

    private var availableSkills: [Skill] {
        capabilitySnapshot.availableSkills
    }

    private func logTaskCapabilityContext(
        source: String,
        level: LogLevel = .info,
        traceID: String? = nil,
        extraFields: [String: String] = [:]
    ) {
        var fields = CapabilityAudit.taskContextFields(source: source, task: task)
        if let traceID { fields["trace_id"] = traceID }
        for (key, value) in extraFields {
            fields[key] = value
        }
        AppLogger.audit(.capabilityChatContext, category: "UI", taskID: task.id, fields: fields, level: level, fieldMaxLength: 240)
    }

    private var currentThreadSnapshot: TaskThreadSnapshot {
        threadViewModel.snapshot ?? TaskThreadSnapshot.placeholder(goal: task.goal, createdAt: task.createdAt)
    }

    private var planStateCacheRefreshTrigger: TaskPlanStateRefreshTrigger {
        TaskPlanStateRefreshTrigger(task: task, planEventRevision: planEventRevision)
    }

    private var runtimeHealth: TaskRuntimeHealth {
        TaskRuntimeHealth.evaluate(
            taskStatus: task.status,
            snapshot: currentThreadSnapshot,
            now: runtimeHealthNow
        )
    }

    var currentPlanState: TaskPlanState {
        cachedPlanStateSnapshot.state
    }

    private var executableApprovedPlan: TaskPlanPayload? {
        let state = currentPlanState
        guard let plan = state.plan,
              TaskPlanService.hasRemainingExecutableSteps(in: plan),
              task.status != .queued,
              task.status != .running,
              !isPlanning else {
            return nil
        }

        switch state.lifecycleStatus {
        case .approved, .executing, .failed:
            return plan
        case .none, .draft, .completed, .cancelled:
            return nil
        }
    }

    private func utilityRuntime(for role: TaskRoleID) -> (configuration: AgentUtilityRuntimeConfiguration, selection: TaskRoleProfileSelection) {
        _ = roleProfileRevision
        return TaskRoleProfileStore.utilityRuntime(
            for: role,
            task: task,
            defaultRuntimeID: task.resolvedRuntimeID.rawValue,
            defaultModel: task.model,
            validationModel: task.model,
            defaultBudget: task.tokenBudget,
            defaultPolicyLevelRaw: defaultAgentPolicyLevelRaw,
            providerSettings: providerSettingsSnapshot.providerSettings,
            cache: runtimeModelCache
        )
    }

    private func alignTaskModelWithRuntime() {
        TaskRuntimeAvailabilityPolicy.alignModelWithCurrentRuntime(
            task: task,
            cache: runtimeModelCache
        )
    }

    private var runtimeModelCache: RuntimeModelAvailabilityCache {
        _ = runtimeModelCacheRevision
        return RuntimeModelAvailabilityCache.appStorage(
            cachedClaudeModelsJSON: claudeAvailableModels,
            cachedCopilotModelsJSON: copilotAvailableModels
        )
    }

    private var runtimeAvailabilityConfiguration: RuntimeProviderAvailabilityConfiguration {
        providerSettingsSnapshot.availabilityConfiguration
    }

    private var runtimeAvailabilitySignature: String {
        providerSettingsSnapshot.signature
    }

    var providerSettingsSnapshot: ProviderSettingsSnapshot {
        RuntimeSettingsSnapshotStore.providerSnapshot(
            claudePath: claudePath,
            copilotPath: copilotPath,
            providerSettingsRevision: runtimeProviderSettingsRevision,
            claudeProviderRaw: claudeProviderRaw,
            vertexProjectID: claudeVertexProjectID,
            vertexRegion: claudeVertexRegion,
            vertexOpusModel: claudeVertexOpusModel,
            vertexSonnetModel: claudeVertexSonnetModel,
            vertexHaikuModel: claudeVertexHaikuModel
        )
    }

    private var chatStatusDisclosureAnimation: Animation? {
        reduceMotion ? .easeInOut(duration: 0.12) : .easeInOut(duration: 0.26)
    }

    private var chatStatusDetailsTransition: AnyTransition {
        guard !reduceMotion else { return .opacity }
        return .asymmetric(
            insertion: .opacity.combined(with: .offset(x: 0, y: -6)),
            removal: .opacity
        )
    }

    private var chatStatusBlockTransition: AnyTransition {
        guard !reduceMotion else { return .opacity }
        return .asymmetric(
            insertion: .opacity.combined(with: .offset(x: 0, y: 8)),
            removal: .opacity
        )
    }

    private var threadScrollSignature: TaskThreadSnapshotReadiness {
        // A rolling window can replace rows without changing count, last item,
        // output length or status. Every applied source revision needs layout.
        threadViewModel.appliedSnapshotReadiness
    }

    // Separate compiler boundaries keep the transcript, sheets and lifecycle
    // modifiers from being inferred as one deeply nested SwiftUI expression.
    private var taskPresentation: some View {
        let dockPresentation = taskDecisionDockPresentation
        let decisionDockVisible = dockPresentation != nil
        let stop = capabilityAttention?.stop(of: task, runID: latestRun?.id, behind: dockPresentation)

        return VStack(spacing: 0) {
            mainContent(decisionDockVisible: decisionDockVisible)
                .frame(maxHeight: .infinity, alignment: .top)

            if let stop {
                CapabilityRepairTaskNotice(stop: stop, task: task) { onRetryTask?(task) } onResume: { onResumeTask?(task) }
                    .taskChatContainerFrame(unobscuredWidth: taskChatUnobscuredWidth)
            }
            if isWorkspaceArchived {
                WorkspaceArchivedTaskFooter(task: task)
            } else {
                composerView(decisionDockPresentation: dockPresentation)
            }
        }
        .navigationTitle("")
        .navigationSubtitle("")
        .toolbar {
            if !usesWorkspaceShell {
                ToolbarItem(placement: .navigation) {
                    taskTitleToolbar(decisionDockVisible: decisionDockVisible)
                }.astraWithoutSharedBackground()
            }
        }
        .preference(key: WorkspaceShellTaskControls.Key.self, value: usesWorkspaceShell
            ? .init(view: AnyView(taskControlBar(decisionDockVisible: decisionDockVisible))) : nil)
        .environment(\.openURL, OpenURLAction { url in
            let destination = TaskGeneratedFiles.shelfDestination(for: url.path)
            guard let route = TaskGeneratedFileOpenRouter.route(
                fileURL: url,
                canOpenInShelf: onOpenGeneratedFile != nil && canOpenGeneratedFileInShelf(destination)
            ),
                  case let .shelf(path) = route,
                  let onOpenGeneratedFile else {
                return .systemAction
            }
            onOpenGeneratedFile(path)
            return .handled
        })
        .sheet(isPresented: $showDiffsSheet) {
            DiffsTabView(task: task)
                .frame(minWidth: 700, minHeight: 500)
        }
        .sheet(isPresented: $showContextPreview) {
            TaskComposerTextReader(draft: composerDraft) { text in
                contextPreviewSheet(for: contextPreviewRequest(messageText: text))
            }
        }
        .sheet(isPresented: $showScheduleEditor) {
            if let ws = task.workspace {
                ScheduleEditorView(
                    workspace: ws,
                    prefillName: task.title,
                    prefillGoal: task.goal,
                    prefillRuntimeID: task.resolvedRuntimeID.rawValue,
                    prefillModel: task.model,
                    prefillBudget: task.tokenBudget,
                    prefillSkillIDs: Set(task.skills.map { $0.id.uuidString }),
                    prefillConversationContext: scheduleConversationContext,
                    prefillSourceTaskID: task.id
                )
            }
        }
        .sheet(isPresented: $showCheckpointBrowser) {
            TaskCheckpointBrowserSheet(
                task: task,
                snapshot: currentThreadSnapshot,
                onRestore: presentForkConfirmation(from:)
            )
            .frame(minWidth: 780, minHeight: 540)
        }
        .sheet(item: $pendingForkRequest) { request in
            TaskForkConfirmationSheet(
                taskTitle: task.title,
                checkpointStep: request.checkpointStep,
                policy: request.policy,
                onConfirm: { mode in createFork(from: request.run, mode: mode, policy: request.policy) }
            )
        }
        .sheet(item: $gitPublishProposal) { proposal in
            GitPullRequestPublishReviewSheet(
                proposal: proposal,
                onPublish: {
                    let receipt = try await TaskGitPullRequestPublishCoordinator(
                        modelContext: modelContext
                    ).publish(task: task, proposal: proposal)
                    gitPublishProposal = nil
                    threadViewModel.refreshSnapshot(for: task)
                    return receipt
                },
                onCancel: { gitPublishProposal = nil }
            )
        }
    }

    private var taskReviewSurface: some View {
        taskPresentation
        .taskGitHubReviewPublication(
            state: githubReviewPublication,
            task: task,
            modelContext: modelContext,
            onResolved: {
                threadViewModel.refreshSnapshot(for: task)
                recomputeDecisionOutcomes()
            }
        )
        .taskConnectorMutationReview(
            state: connectorMutationReview,
            task: task,
            modelContext: modelContext,
            onResolved: { threadViewModel.refreshSnapshot(for: task) }
        )
        .runtimeSensitiveDataSwitchAlert(sensitiveDataSwitchPrompt)
        .taskRepairNotice(repairActionPresentation, taskID: task.id, runID: latestRun?.id)
        .alert("Couldn’t Fork Conversation", isPresented: isForkCreationErrorPresented) {
            Button("OK", role: .cancel) { forkCreationError = nil }
        } message: {
            Text(forkCreationError ?? "The conversation fork could not be created.")
        }
        .alert("Couldn’t Prepare Pull Request", isPresented: isGitPublishPreparationErrorPresented) {
            Button("OK", role: .cancel) { gitPublishPreparationError = nil }
        } message: {
            Text(gitPublishPreparationError ?? "The draft pull request proposal could not be prepared.")
        }
    }

    var body: some View {
        taskReviewSurface
        .task(id: runtimeAvailabilitySignature) {
            await refreshRuntimeAvailability()
        }
        .task(id: task.persistentModelID) {
            await initializeDisplayedTaskState()
        }
        .task(id: planStateCacheRefreshTrigger) {
            refreshPlanStateCache(reason: .planEvent)
        }
        .task(id: headerFileItemsInputSignature) {
            await recomputeHeaderFileItems()
        }
        .task(id: diagnosticFileGroupsInputSignature) {
            await recomputeDiagnosticFileGroups()
        }
        .task(id: runFileChangeCountInputs) {
            await recomputeRunFileChangeCounts()
        }
        .task(id: decisionArtifactPathsInputSignature) {
            await recomputeDecisionArtifactPaths()
        }
        .modifier(TaskRecoveryJournalRefresh(
            key: recoveryJournalProjectionKey,
            taskID: task.id,
            modelContext: modelContext,
            recompute: recomputeRecoveryJournalProjection
        ))
        .task(id: decisionOutcomeInputSignature) {
            recomputeDecisionOutcomes()
        }
        .modifier(TaskMissionControlSnapshotRefresh(
            inputs: missionControlSnapshotInputs,
            stateRevision: $missionControlStateRevision,
            recompute: recomputeMissionControlSnapshot
        ))
        .task(id: verificationLoadRequest) {
            await refreshVerificationPresentation(for: verificationLoadRequest)
        }
        .onAppear {
            isForkSourceVisible = true
            deferTaskViewMutation {
                installPasteMonitor()
            }
        }
        .modifier(TaskOpenResponsivenessLifecycleObserver(
            task: task,
            scope: taskOpenResponsivenessScope,
            stopInitialCorrelation: { threadViewModel.cancelInitialResponsivenessCorrelation(for: task.id) }
        ))
        .onDisappear {
            isForkSourceVisible = false
            pendingPlanStateRefreshTask?.cancel()
            // Here, not in the next task's setup: `ContentView` keys this
            // view with `.id(task.persistentModelID)`, so that setup runs against fresh
            // `@State` and cannot reach the outgoing task's handle.
            pendingContextStateRefreshTask?.cancel()
            threadViewModel.cancelGeneratedFilesRefresh()
            removePasteMonitor()
        }
        .onChange(of: sshReloadTrigger) {
            deferTaskViewMutation {
                loadSSHConnections()
            }
        }
        .onChange(of: isPlanMode) { cancelComposerSubmission() }
        .onChange(of: claudeAvailableModels) {
            deferTaskViewMutation {
                alignTaskModelWithRuntime()
            }
        }
        .onChange(of: copilotAvailableModels) {
            deferTaskViewMutation {
                alignTaskModelWithRuntime()
            }
        }
        .onChange(of: runtimeModelCacheRevision) {
            deferTaskViewMutation {
                alignTaskModelWithRuntime()
            }
        }
        .background {
            ComposerCapabilitySnapshotLoader(workspace: task.workspace) { snapshot in
                capabilitySnapshot = snapshot
            }.equatable()
        }
        .background {
            TaskDecisionOutcomeSaveObserver(task: task, modelContext: modelContext) {
                decisionOutcomeSaveRevision &+= 1
                threadViewModel.requestSnapshotRefresh(for: task)
            }
        }
        .background {
            TaskPlanEventObserver(task: task) {
                planEventRevision &+= 1
            }
        }
        .background {
            TaskThreadChangeObserver(
                task: task,
                generatedFilesLatestRun: currentThreadSnapshot.latestRun,
                onSnapshotChange: { noteThreadSnapshotChange() },
                onGeneratedFilesChange: { noteGeneratedFilesChange() }
            )
        }
        .onChange(of: runtimeHealth.telemetrySignature) { _, _ in
            logRuntimeHealthIfNeeded(reason: "health")
        }
        .onChange(of: threadViewModel.historyLoadState) { _, state in
            if case .failed = state {
                isExpandingWindow = false
                expansionAnchorItemID = nil
            }
        }
        .onReceive(Timer.publish(every: 30, on: .main, in: .common).autoconnect()) { now in
            guard task.status == .running else {
                lastLoggedRuntimeHealthSignature = nil
                return
            }
            runtimeHealthNow = now
            logRuntimeHealthIfNeeded(reason: "timer")
        }
    }

    // These bindings and the `TaskThreadChangeObserver` callbacks live out
    // here: written inline, their closures were solved as part of `body`'s one
    // modifier-chain expression, and that is where CI's compiler ran out of
    // budget.
    private var isForkCreationErrorPresented: Binding<Bool> {
        Binding(get: { forkCreationError != nil }, set: { if !$0 { forkCreationError = nil } })
    }

    private var isGitPublishPreparationErrorPresented: Binding<Bool> {
        Binding(get: { gitPublishPreparationError != nil }, set: { if !$0 { gitPublishPreparationError = nil } })
    }

    private func noteThreadSnapshotChange() {
        deferTaskViewMutation {
            threadViewModel.requestSnapshotRefresh(for: task)
            schedulePlanStateCacheRefreshForRecoveredProgress()
            // `runtimeHealthNow` reaches `body` through `runtimeHealth`, and
            // this closure runs at the raw stream rate: a fresh `Date()` each
            // time invalidated the whole body outside every debounce, paying
            // two SwiftData fetches, the O(events) filter+sort in
            // `TaskRuntimeHealth.evaluate` per pass. Its only consumer compares
            // against a five-minute `TaskRuntimeHealth.quietThreshold`, so whole
            // seconds is enough, and leaving it uncoalesced would make
            // `TaskThreadLiveSnapshotPacer` -- which sizes its interval from
            // measured main-actor occupancy -- throttle the transcript for this
            // body's cost.
            let second = Date().timeIntervalSinceReferenceDate.rounded(.down)
            if runtimeHealthNow.timeIntervalSinceReferenceDate != second {
                runtimeHealthNow = Date(timeIntervalSinceReferenceDate: second)
            }
            logRuntimeHealthIfNeeded(reason: "snapshot")
        }
    }

    private func noteGeneratedFilesChange() {
        deferTaskViewMutation {
            threadViewModel.refreshGeneratedFiles(folder: TaskWorkspaceAccess(task: task).taskFolder)
            // Diagnostics rebuild from `.task(id:)`, which can be cancelled;
            // this revision is how its key hears that files were generated.
            generatedFilesRevision &+= 1
            _ = startContextStateRefresh()
            refreshForkSourceAvailabilityWarning()
        }
    }

    private func logRuntimeHealthIfNeeded(reason: String) {
        guard task.status == .running else {
            lastLoggedRuntimeHealthSignature = nil
            return
        }

        let health = runtimeHealth
        guard health.state != .notRunning else { return }
        let signature = health.telemetrySignature
        guard lastLoggedRuntimeHealthSignature != signature else { return }
        lastLoggedRuntimeHealthSignature = signature

        AppLogger.audit(
            .runtimeProgressState,
            category: "Worker",
            taskID: task.id,
            fields: health.telemetryFields(reason: reason),
            level: health.isAttentionState ? .warning : .debug
        )
    }

    @MainActor
    private func initializeDisplayedTaskState() async {
        guard await waitForViewUpdateBoundary() else { return }

        TaskOpenResponsivenessTelemetry.measurePhase(
            "task_initialization",
            task: task,
            scope: taskOpenResponsivenessScope
        ) {
            isChatAtBottom = true
            chatFollowLayout.reset()
            hasUnseenChatActivity = false
            shouldScrollAfterUserMessage = true
            pendingInitialChatScrollTaskID = task.id
            isExpandingWindow = false
            expansionAnchorItemID = nil
            runtimeHealthNow = Date()
            lastLoggedRuntimeHealthSignature = nil
            alignTaskModelWithRuntime()
            TaskOpenResponsivenessTelemetry.measurePhase(
                "thread_reset",
                task: task,
                scope: taskOpenResponsivenessScope
            ) {
                threadViewModel.reset(
                    for: task,
                    modelContext: modelContext,
                    responsivenessContext: TaskOpenResponsivenessTelemetry.responsivenessContext(
                        task: task,
                        scope: taskOpenResponsivenessScope
                    )
                )
            }
            loadSSHConnections()
            alignTaskAfterRuntimeAvailabilityRefresh()
            initializeTaskPolicySelection()
            cachedVerificationRequest = nil
            cachedVerificationPresentation = nil
            refreshForkSourceAvailabilityWarning()
            refreshPlanStateCache(reason: .taskOpen)
            logRuntimeHealthIfNeeded(reason: "task_lifecycle")
        }
        // Through the same handle the generated-files callback uses, so the
        // two coalesce with each other and not just with themselves. Both end
        // in `applyRefresh`, which scans the task folder on the actor, and a
        // run emitting a change while this is suspended would otherwise put
        // two of those back to back inside the selection window.
        await startContextStateRefresh().value
    }
    private func deferTaskViewMutation(_ operation: @escaping @MainActor () -> Void) {
        Task { @MainActor in
            guard await waitForViewUpdateBoundary() else { return }
            operation()
        }
    }

    private func waitForViewUpdateBoundary() async -> Bool {
        do { try await Task.sleep(nanoseconds: Self.viewUpdateDeferralNanoseconds) } catch { return false }
        return !Task.isCancelled
    }

    private func refreshRuntimeAvailability() async {
        let states = await RuntimeProviderAvailabilityService().states(
            configuration: runtimeAvailabilityConfiguration, cache: .shared
        )
        // .task(id:) cancels this on a signature change or disappearance, and a cancelled refresh
        // returns no states. Short of a full map, keep the previous states rather than drop providers.
        // Recheck at publication too: the task may have been cancelled while
        // its completed answer waited to resume on the UI actor.
        guard !Task.isCancelled, states.count == AgentRuntimeAdapterRegistry.runtimeIDs.count else { return }
        runtimeReadinessStates = states
        alignTaskAfterRuntimeAvailabilityRefresh()
    }

    private func refreshPlanStateCache(reason: TaskPlanStateRefreshReason) {
        guard let snapshot = TaskMainViewPerformanceTelemetry.refreshedPlanStateSnapshot(
            task: task,
            modelContext: modelContext,
            cached: cachedPlanStateSnapshot,
            reason: reason
        ) else { return }
        cachedPlanStateSnapshot = snapshot
    }

    /// Starts a context-state refresh, replacing any already in flight.
    ///
    /// One handle for both entry points: task open awaits it, the
    /// generated-files callback fires and forgets. Cancelling the previous is
    /// what keeps a burst from stacking `applyRefresh` passes.
    @discardableResult
    private func startContextStateRefresh() -> Task<Void, Never> {
        pendingContextStateRefreshTask?.cancel()
        // Opened here, not inside the task: transcript readiness can clear the
        // trace before the closure runs, dropping the sample for a refresh that
        // did complete. This also measures the wait to start.
        let phase = TaskOpenResponsivenessTelemetry.beginPhase(
            "context_state_refresh",
            task: task,
            scope: taskOpenResponsivenessScope
        )
        // Covering the window while a large task opens let App Nap start in the
        // middle of this: the refresh took 14 to 24 s instead of 2.
        let refresh = Task { await AppNapHold.during("Opening a task") { await refreshTaskContextState(phase: phase) } }
        pendingContextStateRefreshTask = refresh
        return refresh
    }

    /// `phase` is opened by the caller, while the trace is still live. See
    /// `startContextStateRefresh`.
    private func refreshTaskContextState(phase: TaskOpenResponsivenessTelemetry.PendingPhase?) async {
        let taskID = task.id
        let announcedSave = await TaskContextStateManager.refreshLoadingOffMainActor(task: task) {
            TaskOpenResponsivenessTelemetry.logContextRefreshBreakdown($0, taskID: taskID)
        }
        // Before the sample, not after it: selecting another task cancels this
        // one's `.task(id:)`, and an abandoned open is not a completed one.
        // Logging it would put supersessions in the same distribution as the
        // opens this phase exists to measure — the bias the capture above was
        // added to prevent, arriving from the other side.
        guard !Task.isCancelled else { return }
        TaskOpenResponsivenessTelemetry.endPhase(phase)
        // Both refreshes below write view state shared with whatever task is
        // now open.
        guard !task.isDeleted else { return }
        refreshForkSourceAvailabilityWarning()
        scheduleVerificationPresentationRefresh()
        // A refresh can move the task folder off the legacy layout, and so can
        // one cancelled after migrating, before reaching here. No key sees the
        // folder move (they key on the workspace path to stay out of the
        // filesystem), so each cache built from it is checked against the
        // folder it was built from, not against the folder before this pass.
        let folder = TaskWorkspaceAccess(task: task).taskFolder
        noteContextRefreshForMissionControl(announcedSave: announcedSave, folder: folder)
        noteContextRefreshForFileChangeCounts(folder: folder)
        if folder != threadViewModel.generatedFilesFolder {
            threadViewModel.refreshGeneratedFiles(folder: folder)
            generatedFilesRevision &+= 1
        }
    }

    private func scheduleVerificationPresentationRefresh() {
        guard let request = verificationLoadRequest else {
            pendingVerificationPresentationRefreshTask?.cancel()
            pendingVerificationPresentationRefreshTask = nil
            cachedVerificationRequest = nil
            cachedVerificationPresentation = nil
            return
        }
        pendingVerificationPresentationRefreshTask?.cancel()
        pendingVerificationPresentationRefreshTask = Task { @MainActor in
            await refreshVerificationPresentation(for: request)
        }
    }

    /// Thread changes only affect the plan projection through
    /// `TaskPlanService.applyRecoveredProtocolProgress`, which reads step
    /// progress out of run output. That recovery pass is a no-op until a plan
    /// exists, so skip the read entirely when there is nothing to apply it to.
    /// Plan creation itself arrives as a durable event and is picked up by
    /// `planStateCacheRefreshTrigger`.
    private func schedulePlanStateCacheRefreshForRecoveredProgress() {
        guard cachedPlanStateSnapshot.state.plan != nil else { return }
        schedulePlanStateCacheRefresh(reason: .recoveredProgress)
    }

    private func schedulePlanStateCacheRefresh(reason: TaskPlanStateRefreshReason) {
        pendingPlanStateRefreshTask?.cancel()
        pendingPlanStateRefreshTask = Task { @MainActor in
            await Task.yield()
            guard !Task.isCancelled else { return }
            refreshPlanStateCache(reason: reason)
        }
    }

    private func alignTaskAfterRuntimeAvailabilityRefresh() {
        TaskRuntimeAvailabilityPolicy.alignAfterReadinessRefresh(
            task: task,
            runtimeReadinessStates: runtimeReadinessStates,
            cache: runtimeModelCache
        )
    }

    // MARK: - Header Actions

    private func taskTitleToolbar(decisionDockVisible: Bool) -> some View {
        HStack(alignment: .center, spacing: 10) {
            taskTitleGroup
            taskControlBar(decisionDockVisible: decisionDockVisible)
        }
        .padding(.leading, 12)
        .padding(.trailing, 8)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: 560, alignment: .leading)
        .accessibilityElement(children: .contain)
    }

    private var taskTitleGroup: some View {
        Text(task.title)
            .font(Stanford.ui(14, weight: .semibold))
            .foregroundStyle(Stanford.black)
            .lineLimit(1)
            .truncationMode(.tail)
            .layoutPriority(1)
            .frame(maxWidth: 420, alignment: .leading)
    }

    private func taskControlBar(decisionDockVisible: Bool) -> some View {
        HStack(spacing: 6) {
            filesButton
            // While the dock is visible its Details inspector owns the
            // diagnostics entry ("Open Diagnostics"); showing the header chip
            // too reads as a second diagnostics button.
            if diagnosticFileCount > 0, !decisionDockVisible {
                diagnosticsButton
            }
            if task.status != .draft {
                moreMenu
            }
        }
        .controlSize(.small)
        .frame(height: 30, alignment: .center)
        // Anchored here (not on the chip): the diagnostics index must still be
        // able to present as the fallback surface when the chip is hidden.
        .popover(isPresented: $isShowingDiagnosticsPopover, arrowEdge: .top) {
            taskDiagnosticsPopover
                .frame(width: 380)
        }
    }

    private var filesButton: some View {
        Button {
            isShowingFilesPopover.toggle()
        } label: {
            HStack(spacing: 5) {
                Image(systemName: isShowingFilesPopover ? "doc.text.fill" : "doc.text")
                    .font(Stanford.ui(12, weight: .medium))
                if headerFileCount > 0 {
                    Text("Files \(headerFileCount)")
                        .font(Stanford.caption(11).weight(.medium))
                }
            }
            .foregroundStyle(isShowingFilesPopover ? Stanford.lagunita : .secondary)
            .padding(.horizontal, headerFileCount > 0 ? 8 : 6)
            .frame(height: 26)
            .background {
                if isShowingFilesPopover {
                    Capsule()
                        .fill(Stanford.lagunita.opacity(0.10))
                }
            }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .popover(isPresented: $isShowingFilesPopover, arrowEdge: .top) {
            taskFilesPopover
                .frame(width: 340)
        }
        .help(headerFileCount == 0 ? "Task files" : "\(headerFileCount) task file\(headerFileCount == 1 ? "" : "s")")
        .accessibilityLabel(headerFileCount == 0 ? "Task files" : "\(headerFileCount) task files")
    }

    private var diagnosticsButton: some View {
        Button {
            isShowingDiagnosticsPopover.toggle()
            Task {
                await recomputeDiagnosticFileGroups()
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: isShowingDiagnosticsPopover ? "stethoscope.circle.fill" : "stethoscope")
                    .font(Stanford.ui(12, weight: .medium))
                Text("Diagnostics \(diagnosticFileCount)")
                    .font(Stanford.caption(11).weight(.medium))
            }
            .foregroundStyle(isShowingDiagnosticsPopover ? Stanford.lagunita : .secondary)
            .padding(.horizontal, 8)
            .frame(height: 26)
            .background {
                if isShowingDiagnosticsPopover {
                    Capsule()
                        .fill(Stanford.lagunita.opacity(0.10))
                }
            }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help("\(diagnosticFileCount) diagnostic file\(diagnosticFileCount == 1 ? "" : "s")")
        .accessibilityLabel("\(diagnosticFileCount) diagnostic files")
    }

    private var headerFileCount: Int {
        TaskFilesPopoverPresentation(items: headerFileItems, inputs: task.inputs).fileCount
    }

    private var diagnosticFileCount: Int {
        diagnosticFileGroupsCache.reduce(0) { $0 + $1.items.count }
    }

    /// Cached header file list. `TaskFileIndex.headerItems` does synchronous
    /// `fileExists` + `attributesOfItem` syscalls per candidate path; reading it
    /// from a `body` computed property meant the walk ran on the main actor ~5×
    /// per render (once per `headerFileCount` read). It is now recomputed
    /// off-main by `recomputeHeaderFileItems()` only when the inputs change.
    /// See the UI responsiveness audit (Cluster 2).
    private var headerFileItems: [TaskFileItem] {
        guard headerFileItemsCache?.scope == TaskAttachmentHistoryScope(task: task) else { return [] }
        return headerFileItemsCache?.items ?? []
    }

    /// Cheap, syscall-free signature of the inputs that determine the header
    /// file list (candidate paths only). Gates the off-main recompute below.
    /// The task folder's files count only by revision: joining them all was a
    /// ~6 MB string per body pass on a 30,000-file folder.
    private var headerFileItemsInputSignature: String {
        let runChangePaths = currentThreadSnapshot.sortedRuns.flatMap { run in
            run.fileChanges.map(\.path)
        }
        return ([TaskAttachmentHistoryScope(task: task).signature] + runChangePaths
            + ["generated:\(threadViewModel.generatedFilePathsRevision)"]
            + task.inputs
            + currentThreadSnapshot.sortedEvents.filter {
                TaskAttachmentLedger.userAuthoredMessageTypes.contains($0.type)
                    || $0.type == TaskEventTypes.Conversation.attachments.rawValue
            }.map { $0.id.uuidString }).joined(separator: "|")
    }

    private func recomputeHeaderFileItems() async {
        let inputs = task.inputs
        let access = TaskWorkspaceAccess(task: task)
        let taskFolder = access.taskFolder
        let workspacePath = access.effectiveWorkspacePath
        let scope = TaskAttachmentHistoryScope(task: task)
        let container = modelContext.container
        let read = Task.detached(priority: .userInitiated) {
            let context = ModelContext(container)
            context.autosaveEnabled = false
            return try TaskHeaderFilesReader.items(scope: scope, inputs: inputs, taskFolder: taskFolder,
                workspacePath: workspacePath, modelContext: context)
        }
        do {
            let items = try await withTaskCancellationHandler { try await read.value } onCancel: { read.cancel() }
            guard !Task.isCancelled, scope == TaskAttachmentHistoryScope(task: task) else { return }
            headerFileItemsCache = (scope, items)
        } catch is CancellationError {
            return
        } catch {
            AppLogger.error("Task files could not be read: \(error.localizedDescription)", category: "UI")
        }
    }

    private var headerTextShelfFileItems: [TaskFileItem] {
        TaskGeneratedFileOpenRouter.textShelfItems(headerFileItems)
    }

    private var canOpenHeaderTextShelfItems: Bool {
        TaskGeneratedFileOpenRouter.canOpenTextShelfItems(
            headerFileItems,
            canOpenInShelf: onOpenGeneratedFile != nil && canOpenGeneratedFileInShelf(.files)
        )
    }

    private func openHeaderFileItem(_ item: TaskFileItem) {
        isShowingFilesPopover = false
        openGeneratedFile(path: item.path, destination: item.destination)
    }

    private func openHeaderTextFilesInShelf() {
        guard canOpenHeaderTextShelfItems,
              let onOpenGeneratedFile else { return }
        let items = headerTextShelfFileItems
        isShowingFilesPopover = false
        for item in items {
            onOpenGeneratedFile(item.path)
        }
    }

    private func openGeneratedFile(path: String, destination: TaskGeneratedFileShelfDestination?) {
        switch TaskGeneratedFileOpenRouter.route(
            path: path,
            destination: destination,
            canOpenInShelf: onOpenGeneratedFile != nil && canOpenGeneratedFileInShelf(destination)
        ) {
        case let .shelf(path):
            onOpenGeneratedFile?(path)
        case let .system(path):
            NSWorkspace.shared.open(URL(fileURLWithPath: path))
        }
    }

    private func formatHeaderFileSize(_ size: Int64) -> String {
        guard size > 0 else { return "" }
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useKB, .useMB]
        formatter.countStyle = .file
        return formatter.string(fromByteCount: size)
    }

    private var taskFilesPopover: some View {
        let folder = TaskWorkspaceAccess(task: task).taskFolder
        return TaskFilesPopoverView(task: task, items: headerFileItems,
            canOpenTextFiles: canOpenHeaderTextShelfItems, formatSize: formatHeaderFileSize,
            onOpenFile: openHeaderFileItem, onOpenTextFiles: openHeaderTextFilesInShelf,
            onOpenFolder: folder.isEmpty ? nil : {
                isShowingFilesPopover = false
                NSWorkspace.shared.open(URL(fileURLWithPath: folder))
            })
    }

    private var taskDiagnosticsPopover: some View {
        let groups = diagnosticFileGroupsCache

        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "wrench.and.screwdriver")
                    .font(Stanford.ui(13, weight: .semibold))
                    .foregroundStyle(Stanford.lagunita)
                Text("Diagnostics")
                    .font(Stanford.body(13).weight(.semibold))
                    .foregroundStyle(Stanford.black)
                Spacer()
                if diagnosticFileCount > 0 {
                    Text("\(diagnosticFileCount)")
                        .font(Stanford.caption(11).weight(.semibold))
                        .foregroundStyle(Stanford.coolGrey)
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 12)
            .padding(.bottom, 8)

            Divider()

            if groups.isEmpty {
                VStack(alignment: .leading, spacing: 5) {
                    Text("No diagnostics")
                        .font(Stanford.body(13).weight(.medium))
                        .foregroundStyle(Stanford.black)
                    Text("Runtime logs and task package internals will appear here.")
                        .font(Stanford.caption(12))
                        .foregroundStyle(.secondary)
                }
                .padding(12)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(groups) { group in
                            HStack(spacing: 6) {
                                Image(systemName: group.systemImage)
                                    .font(Stanford.ui(11, weight: .medium))
                                    .foregroundStyle(Stanford.coolGrey)
                                Text(group.title)
                                    .font(Stanford.caption(11).weight(.semibold))
                                    .foregroundStyle(Stanford.coolGrey)
                                Spacer()
                                Text("\(group.items.count)")
                                    .font(Stanford.caption(10).weight(.medium))
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.horizontal, 12)
                            .padding(.top, 10)
                            .padding(.bottom, 4)

                            ForEach(group.items) { item in
                                Button {
                                    // In-app first: text diagnostics open in the
                                    // Files shelf viewer; only genuinely
                                    // unviewable files leave the app.
                                    isShowingDiagnosticsPopover = false
                                    openGeneratedFile(
                                        path: item.path,
                                        destination: TaskGeneratedFiles.shelfDestination(for: item.path)
                                    )
                                } label: {
                                    HStack(spacing: 9) {
                                        Image(systemName: Formatters.fileIcon(for: item.path))
                                            .font(Stanford.ui(12))
                                            .foregroundStyle(Stanford.coolGrey)
                                            .frame(width: 18)

                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(item.name)
                                                .font(Stanford.body(12).weight(.medium))
                                                .foregroundStyle(Stanford.black)
                                                .lineLimit(1)
                                            Text(item.relativePath)
                                                .font(Stanford.caption(10))
                                                .foregroundStyle(.tertiary)
                                                .lineLimit(1)
                                                .truncationMode(.middle)
                                        }

                                        Spacer(minLength: 8)

                                        let size = formatHeaderFileSize(item.size)
                                        if !size.isEmpty {
                                            Text(size)
                                                .font(Stanford.caption(10))
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 6)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .contextMenu {
                                    Button {
                                        NSPasteboard.general.clearContents()
                                        NSPasteboard.general.setString(item.path, forType: .string)
                                    } label: {
                                        Label("Copy Path", systemImage: "doc.on.doc")
                                    }
                                    Button {
                                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: item.path)])
                                    } label: {
                                        Label("Reveal in Finder", systemImage: "folder")
                                    }
                                }
                                .help("Open diagnostic file")
                            }
                        }
                    }
                }
                .frame(maxHeight: 380)
            }

            Divider()

            HStack {
                Spacer()
                if !TaskWorkspaceAccess(task: task).taskFolder.isEmpty {
                    Button {
                        isShowingDiagnosticsPopover = false
                        NSWorkspace.shared.open(URL(fileURLWithPath: TaskWorkspaceAccess(task: task).taskFolder))
                    } label: {
                        Label("Open task folder", systemImage: "folder")
                            .font(Stanford.caption(12).weight(.medium))
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(Stanford.lagunita)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
        }
        .background(Stanford.panelBackground)
    }

    @ViewBuilder
    private func mainContent(decisionDockVisible: Bool) -> some View {
        summaryContent(decisionDockVisible: decisionDockVisible)
    }

    private func contextPreviewRequest(messageText: String) -> PromptContextPreviewRequest {
        PromptContextPreviewPresentation.request(
            taskStatus: task.status,
            hasProviderSession: task.hasProviderSession,
            messageText: messageText,
            attachedFiles: attachedFiles
        )
    }

    @ViewBuilder
    private func contextPreviewSheet(for request: PromptContextPreviewRequest) -> some View {
        if let manifest = contextPreviewManifest(for: request) {
            PromptContextPreviewSheet(
                manifest: manifest,
                orientationDirectory: TaskWorkspaceAccess(task: task).codeWorkingDirectory
            )
                .frame(minWidth: 700, minHeight: 600)
        } else {
            PromptContextPreviewUnavailableSheet(
                reason: request.unavailableReason ?? "No provider prompt is pending."
            )
        }
    }

    private func contextPreviewManifest(for request: PromptContextPreviewRequest) -> PromptAssemblyManifest? {
        switch request.kind {
        case .initialRun:
            return AgentPromptBuilder.buildPromptAssembly(for: task)
        case .followUp:
            guard let followUpMessage = request.followUpMessage else { return nil }
            return AgentPromptBuilder.buildFreshFollowUpPromptAssembly(
                message: followUpMessage,
                task: task
            )
        case .unavailable:
            return nil
        }
    }

    /// Snapshot the conversation at routine creation time.
    /// Captures user messages and agent responses chronologically.
    private var scheduleConversationContext: String {
        if let exactContext = exactRecentTaskConversationContext() {
            return exactContext
        }

        return snapshotConversationContext(includePlanningAndSystem: true)
    }

    private func exactRecentTaskConversationContext(
        includePlanningAndSystem: Bool = true
    ) -> String? {
        guard let transcript = AgentPromptBuilder.buildRecentConversationTranscript(for: task) else {
            return nil
        }

        var sections = [
            "Current task goal:\n\(task.goal)",
            "Recent task conversation transcript:\n\(transcript)"
        ]

        if includePlanningAndSystem {
            let supplemental = supplementalPlanningAndSystemContext()
            if !supplemental.isEmpty {
                sections.append("Recent planning and system context:\n\(supplemental)")
            }
        }

        return sections.joined(separator: "\n\n")
    }

    private func supplementalPlanningAndSystemContext() -> String {
        currentThreadSnapshot.conversationItems.compactMap { item in
            switch item {
            case .planUserMessage(let text, _):
                return "User planning: \(text)"
            case .planAssistantMessage(let text, _):
                return "Planning assistant: \(text)"
            case .scheduleResult(let text, _):
                return "Routine result: \(text)"
            case .systemInfo, .systemNotes, .externalAction, .agentCommands:
                return item.systemContextLine
            case .recapResult(let text, _):
                return "Recap: \(text)"
            case .agentResponse(let run):
                return currentThreadSnapshot.timeline(for: run).commandContextLine.map { "System: \($0)" }
            case .userMessage, .systemError:
                return nil
            }
        }.joined(separator: "\n\n")
    }

    private func snapshotConversationContext(includePlanningAndSystem: Bool) -> String {
        var lines: [String] = ["Current task goal:\n\(task.goal)"]

        for item in currentThreadSnapshot.conversationItems.dropFirst().suffix(24) {
            switch item {
            case .userMessage(_, let text, _):
                lines.append("User: \(text)")
            case .planUserMessage(let text, _):
                if includePlanningAndSystem {
                    lines.append("User planning: \(text)")
                }
            case .planAssistantMessage(let text, _):
                if includePlanningAndSystem {
                    lines.append("Planning assistant: \(text)")
                }
            case .agentResponse(let run):
                let protocolState = currentThreadSnapshot.protocolState(for: run)
                let outputPresentation = currentThreadSnapshot.outputPresentation(for: run)
                let response = outputPresentation.hasDisplayText
                    ? outputPresentation.displayText
                    : (protocolState.completionSummary ?? "")
                let output = String(response.prefix(3000))
                if includePlanningAndSystem, let commands = currentThreadSnapshot.timeline(for: run).commandContextLine {
                    lines.append("System: \(commands)")
                }
                lines.append("Agent: \(output)")
            case .scheduleResult(let text, _):
                if includePlanningAndSystem {
                    lines.append("Routine result: \(text)")
                }
            case .systemInfo, .systemNotes, .externalAction, .agentCommands, .systemError:
                if includePlanningAndSystem, let line = item.systemContextLine {
                    lines.append(line)
                }
            case .recapResult(let text, _):
                if includePlanningAndSystem { lines.append("Recap: \(text)") }
            }
        }

        return lines.joined(separator: "\n\n")
    }

    private var isCreatingScheduleForCurrentTask: Bool {
        scheduleCreationTaskID == task.id
    }

    private var currentScheduleStatusMessage: String? {
        guard scheduleStatusMessage?.taskID == task.id else { return nil }
        return scheduleStatusMessage?.text
    }

    private var currentVerificationPresentation: TaskVerificationPresentation? {
        guard cachedVerificationRequest == verificationLoadRequest else { return nil }
        return cachedVerificationPresentation
    }

    @MainActor
    private func refreshVerificationPresentation(for request: TaskVerificationLoadRequest?) async {
        guard let request else {
            cachedVerificationRequest = nil
            cachedVerificationPresentation = nil
            return
        }
        let presentation = await TaskVerificationPresentationLoader.presentation(
            isFinished: true,
            taskFolder: request.taskFolder
        )
        guard verificationLoadRequest == request else { return }
        cachedVerificationRequest = request
        cachedVerificationPresentation = presentation
    }

    private func setScheduleStatusMessage(_ message: String, for taskID: UUID? = nil) {
        scheduleStatusMessage = TaskScopedStatusMessage(taskID: taskID ?? task.id, text: message)
    }

    private func clearScheduleStatusMessage(for taskID: UUID? = nil) {
        let scopedTaskID = taskID ?? task.id
        if scheduleStatusMessage?.taskID == scopedTaskID {
            scheduleStatusMessage = nil
        }
    }

    private func approveMissionCorrection(_ correctiveStepID: String) {
        TaskCorrectiveWorkService.approveStep(
            task: task,
            correctiveStepID: correctiveStepID,
            modelContext: modelContext
        )
        MissionControlPresentation.recordAction(
            TaskMissionActionEventTypes.approved,
            task: task,
            correctiveStepID: correctiveStepID,
            modelContext: modelContext
        )
        WorkspacePersistenceCoordinator.saveAndAutoExport(workspace: task.workspace, modelContext: modelContext)
    }

    private func dismissMissionCorrection(_ correctiveStepID: String) {
        let reason = "Dismissed from Mission Control."
        TaskCorrectiveWorkService.dismissStep(
            task: task,
            correctiveStepID: correctiveStepID,
            reason: reason,
            modelContext: modelContext
        )
        MissionControlPresentation.recordAction(
            TaskMissionActionEventTypes.dismissed,
            task: task,
            correctiveStepID: correctiveStepID,
            reason: reason,
            modelContext: modelContext
        )
        WorkspacePersistenceCoordinator.saveAndAutoExport(workspace: task.workspace, modelContext: modelContext)
    }

    private func createMissionCorrectionTask(_ correctiveStepID: String) {
        let child = TaskCorrectiveWorkService.createCorrectiveTask(
            from: task,
            correctiveStepID: correctiveStepID,
            modelContext: modelContext
        )
        MissionControlPresentation.recordAction(
            TaskMissionActionEventTypes.correctionCreated,
            task: task,
            correctiveStepID: correctiveStepID,
            correctiveTaskID: child?.id,
            modelContext: modelContext
        )
        WorkspacePersistenceCoordinator.saveAndAutoExport(workspace: task.workspace, modelContext: modelContext)
    }

    private var moreMenu: some View {
        Menu {
            WorkspaceShellTaskMenuItems(place: .first)
            Section {
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(task.id.uuidString, forType: .string)
                    showCopyConfirmation = true
                    Task {
                        try? await Task.sleep(nanoseconds: 1_500_000_000)
                        await MainActor.run { showCopyConfirmation = false }
                    }
                } label: {
                    Label(showCopyConfirmation ? "Copied Task ID" : "Copy Task ID", systemImage: "number")
                }

                if task.tokensUsed > 0 {
                    Label(Formatters.formatTokens(task.tokensUsed), systemImage: "number")
                }
                if task.tokenBudget > 0 {
                    Label("Budget \(Formatters.formatTokens(task.tokenBudget))", systemImage: "speedometer")
                } else {
                    Label("Budget unlimited", systemImage: "speedometer")
                }
                if task.costUSD > 0 {
                    Label(String(format: "$%.2f", task.costUSD), systemImage: "dollarsign.circle")
                }
                if let run = latestRun, let completed = run.completedAt {
                    let durationSec = Int(completed.timeIntervalSince(run.startedAt))
                    Label(formatDuration(durationSec), systemImage: "clock")
                }
                if let run = latestRun, run.inputTokens > 0 {
                    Label("Context \(Formatters.formatTokens(run.inputTokens))/200.0k", systemImage: "circle.dashed")
                }
            }

            Section {
                Button {
                    ChatCopyButton.write(TaskConversationMarkdown.conversation(
                        title: task.title,
                        snapshot: currentThreadSnapshot,
                        omitsEarlierMessages: threadViewModel.hasEarlierHistory,
                        omitsNewerMessages: threadViewModel.hasNewerHistory
                    ))
                } label: {
                    Label("Copy Conversation", systemImage: "doc.on.doc")
                }

                Button {
                    if let run = currentThreadSnapshot.sortedRuns.last {
                        ChatCopyButton.write(copiedTurn(run))
                    }
                } label: {
                    Label("Copy Last Turn", systemImage: "text.bubble")
                }
                .disabled(currentThreadSnapshot.sortedRuns.isEmpty)

                TaskNewWorkMenuItems(
                    hasRuns: !currentThreadSnapshot.sortedRuns.isEmpty, showsContextPreview: $showContextPreview,
                    showsCheckpoints: $showCheckpointBrowser, showsRoutineEditor: $showScheduleEditor
                )
            }
            WorkspaceShellTaskMenuItems(place: .last)
        } label: {
            Image(systemName: "ellipsis")
                .font(Stanford.ui(13, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: 26, height: 26)
                .contentShape(Circle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .buttonStyle(.plain)
        .frame(width: 26)
        .help("More actions")
    }

    private func summaryContent(decisionDockVisible: Bool) -> some View {
        ScrollViewReader { proxy in
            GeometryReader { viewport in
                let chatViewportWidth = TaskChatLayoutGeometry.visibleViewportWidth(
                    proposedWidth: viewport.size.width,
                    unobscuredWidth: taskChatUnobscuredWidth
                )
                ScrollView {
                    // `VStack`, not `LazyVStack`: the lazy stack's item-phase cache is
                    // the write side of a layout live-lock. Every selectable `Text`
                    // below is hosted in a SwiftUI `SelectionOverlay` NSView, and
                    // `SelectionOverlay.updateNSView` ->
                    // `FallbackAlignmentProvider.update(in:axis:)` -> `-[NSControl setFont:]`
                    // invalidates that view's intrinsic content size on every layout
                    // pass, so a row's measured height never settles.
                    // `LazyLayoutCacheItem.AllItemsPhaseMutation` then writes the
                    // unsettled phase back into the AttributeGraph
                    // (`AG::Graph::value_set` -> `propagate_dirty`), re-running layout.
                    // Both halves run inside one `GraphHost.flushTransactions()`, which
                    // drains until empty and therefore never returns: on 2026-08-18 the
                    // app spun there for 2h56m at 99% CPU on a FIVE-row transcript,
                    // growing to 32 GB because the run loop never reached an
                    // autorelease-pool drain. A plain stack has no phase cache, so the
                    // cycle has no write side. The transcript is history-windowed
                    // (`hasEarlierHistory` / `requestEarlierHistory`), so this renders a
                    // bounded page rather than the whole thread.
                    VStack(alignment: .leading, spacing: 10) {
                        Color.clear
                            .frame(height: 1)
                            .id("chatTop")
                            .background(chatTopPositionReader())
                        chatThreadContent(decisionDockVisible: decisionDockVisible)
                        Color.clear
                            .frame(height: 1)
                            .id("chatBottom")
                            .background(chatBottomPositionReader())
                            .background(TaskChatScrollInteractionReader { isAtBottom in
                                handleUserChatScroll(isAtBottom: isAtBottom)
                            })
                    }
                    .frame(
                        maxWidth: TaskChatLayoutGeometry.columnMaxWidth(for: chatViewportWidth),
                        alignment: .leading
                    )
                    .padding(
                        .horizontal,
                        TaskChatLayoutGeometry.horizontalPadding(for: chatViewportWidth)
                    )
                    .padding(.vertical, 16)
                    .frame(width: chatViewportWidth)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .coordinateSpace(name: "task-chat-scroll")
                .environment(\.conversationSelection, conversationSelection)
                .overlay(alignment: .bottomTrailing) {
                    ConversationQuoteChip(selection: conversationSelection)
                        .padding(.trailing, 18)
                        .padding(.bottom, 10)
                }
                .onAppear {
                    // The closure holds the draft and the reply's focus, not
                    // this view: the view's state holds the selection, and a
                    // closure in it that held the view would keep the task's
                    // whole thread alive after the task is closed.
                    conversationSelection.isReplyAvailable = isReplyAvailable
                    let draft = composerDraft
                    let replyFocus = $isComposerFocused
                    conversationSelection.onQuote = { selection in
                        guard let quoted = ConversationQuote.draft(adding: selection, to: draft.text) else { return }
                        draft.text = quoted
                        replyFocus.wrappedValue = true
                    }
                }
                .onDisappear {
                    conversationSelection.onQuote = nil
                }
                // The reply is closed to typing during a run.
                .onChange(of: isReplyAvailable) { conversationSelection.isReplyAvailable = isReplyAvailable }
                .overlay(alignment: .bottom) {
                    newActivityPill(proxy: proxy)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                        .animation(.easeOut(duration: 0.18), value: isChatAtBottom)
                        .animation(.easeOut(duration: 0.18), value: hasUnseenChatActivity)
                }
                .onPreferenceChange(ChatBottomPositionPreferenceKey.self) { bottomMinY in
                    let measuredSnapshot = threadScrollSignature
                    let measuredInput = chatFollowLayout.inputRevision
                    let followingLayout = chatFollowLayout.shouldDeferBottomChange(
                        isFollowing: isChatAtBottom && !isExpandingWindow, snapshot: measuredSnapshot)
                    deferTaskViewMutation {
                        guard measuredSnapshot == threadScrollSignature,
                              measuredInput == chatFollowLayout.inputRevision else { return }
                        updateChatBottomState(bottomMinY: bottomMinY, viewportHeight: viewport.size.height,
                                              followingLayoutAtMeasurement: followingLayout)
                    }
                    recordTranscriptReadinessIfAvailable()
                    // Not wrapped in deferTaskViewMutation: this only feeds the watchdog's
                    // internal (non-@State) bookkeeping, so it carries none of the
                    // AttributeGraph-cycle risk that motivates deferring the @State
                    // mutation above.
                    scrollRecoveryWatchdog.sentinelDidUpdate(bottomMinY: bottomMinY) { liveBottomMinY in
                        recoverFromParkedScroll(proxy: proxy, bottomMinY: liveBottomMinY)
                    }
                }
                .onPreferenceChange(ChatTopPositionPreferenceKey.self) { topMinY in
                    deferTaskViewMutation {
                        handleChatTopPositionChange(topMinY: topMinY)
                    }
                }
                .task(id: threadViewModel.appliedSnapshotReadiness) {
                    guard threadViewModel.appliedSnapshotReadiness.isReady(for: task),
                          await waitForViewUpdateBoundary() else { return }
                    recordTranscriptReadinessIfAvailable()
                }
                .onAppear {
                    deferTaskViewMutation {
                        scrollChatToBottom(proxy, animated: false)
                    }
                }
                .onChange(of: threadScrollSignature) { oldValue, newValue in
                    deferTaskViewMutation {
                        handleThreadScrollChange(
                            oldSignature: oldValue,
                            newSignature: newValue,
                            proxy: proxy
                        )
                    }
                }
            }
        }
    }

    private func recordTranscriptReadinessIfAvailable() {
        guard threadViewModel.appliedSnapshotReadiness.isReady(for: task) else { return }
        TaskOpenResponsivenessTelemetry.transcriptBecameReady(
            task: task,
            snapshot: currentThreadSnapshot,
            appliedSnapshotRevision: threadViewModel.appliedSnapshotRevision,
            cacheState: threadViewModel.lastSnapshotCacheState,
            snapshotAppliedUptimeNanoseconds: threadViewModel.lastSnapshotAppliedUptimeNanoseconds,
            scope: taskOpenResponsivenessScope
        )
        threadViewModel.completeInitialResponsivenessTrace(for: task.id)
    }

    @ViewBuilder
    private func chatThreadContent(decisionDockVisible: Bool) -> some View {
        PerformanceSignposts.renderTaskThread {
            chatThreadContentBody(decisionDockVisible: decisionDockVisible)
        }
    }

    @ViewBuilder
    private func chatThreadContentBody(decisionDockVisible: Bool) -> some View {
        forkBanners

        if !currentThreadSnapshot.latestAgentPlanItems.isEmpty {
            agentPlanPanel(items: currentThreadSnapshot.latestAgentPlanItems)
                .padding(.horizontal, 14)
        }

        if threadViewModel.hasEarlierHistory || threadViewModel.historyLoadState != .idle {
            TaskThreadHistoryControl(
                state: threadViewModel.historyLoadState,
                onLoad: requestEarlierHistory,
                onRetry: retryEarlierHistory
            )
                .padding(.horizontal, 14)
        }

        TaskThreadLoadingGate(isLoading: !threadViewModel.appliedSnapshotReadiness.isReady(for: task)) { conversationItemsList(decisionDockVisible: decisionDockVisible) }
    }

    // Fetch turn-request snapshots once per body pass, not per `.userMessage`
    // row (was O(messages) DB fetches per render), bounded to active requests
    // plus the visible window's own bubbles. Plain func so `let` is legal.
    private func conversationItemsList(decisionDockVisible: Bool) -> some View {
        let snapshots = turnRequestSnapshots(visibleMessageEventIDs: currentThreadSnapshot.conversationItems.compactMap { item -> UUID? in
            if case .userMessage(let eventID, _, _) = item { return eventID } else { return nil }
        })
        return ForEach(currentThreadSnapshot.conversationItems) { item in
            conversationItemView(item, turnRequestSnapshots: snapshots, decisionDockVisible: decisionDockVisible)
                .id(item.id)
        }
    }

    private var shouldShowPendingApprovalStatus: Bool {
        task.status == .pendingUser && (latestRun?.output.isEmpty ?? true)
    }

    private var pendingApprovalStatusDetail: String {
        hasOpenRuntimePermissionApprovalRequest
            ? (pendingRuntimePermissionDecision?.compactAuditSummary ?? pendingApprovalSurfaceSummary)
            : "Use the review controls above the composer to continue."
    }

    @ViewBuilder
    private func conversationItemView(
        _ item: TaskConversationItem,
        turnRequestSnapshots: [TaskTurnRequestSnapshot],
        decisionDockVisible: Bool
    ) -> some View {
        switch item {
        case .userMessage(let eventID, let text, let timestamp):
            chatUserBubble(
                text: text,
                timestamp: timestamp,
                lifecycle: eventID.flatMap { TaskTurnMessageLifecyclePresentation.resolve(
                    messageEventID: $0,
                    requests: turnRequestSnapshots
                ) }
            )
        case .planUserMessage(let text, let timestamp):
            chatUserBubble(text: text, timestamp: timestamp, lifecycle: nil)
        case .planAssistantMessage(let text, let timestamp):
            planAssistantBubble(text: text, timestamp: timestamp)
        case .agentResponse(let run):
            chatAgentBubble(run: run, decisionDockVisible: decisionDockVisible)
        case .scheduleResult(let text, let timestamp):
            scheduleResultBubble(text: text, timestamp: timestamp)
        case .systemInfo(let text, let timestamp, let count):
            systemInfoBubble(text: text, timestamp: timestamp, count: count)
        case .systemNotes(let group): TaskSystemNoteGroupRow(group: group)
        case .recapResult(let text, let timestamp):
            recapBubble(text: text, timestamp: timestamp)
        case .externalAction(let record):
            ExternalActionRecordRow(record: record)
        case .agentCommands(let activity):
            AgentCommandActivityRow(activity: activity)
        case .systemError(_, let text, _, let count): TaskSystemErrorRow(text: text, count: count)
        }
    }

    private func chatBottomPositionReader() -> some View {
        GeometryReader { proxy in
            Color.clear.preference(
                key: ChatBottomPositionPreferenceKey.self,
                value: proxy.frame(in: .named("task-chat-scroll")).minY
            )
        }
    }

    private func chatTopPositionReader() -> some View {
        GeometryReader { proxy in
            Color.clear.preference(
                key: ChatTopPositionPreferenceKey.self,
                value: proxy.frame(in: .named("task-chat-scroll")).minY
            )
        }
    }

    private func handleChatTopPositionChange(topMinY: CGFloat) {
        guard topMinY > -300, !isChatAtBottom else { return }
        guard pendingInitialChatScrollTaskID != task.id else { return }
        guard threadViewModel.hasEarlierHistory else { return }
        guard !isExpandingWindow else { return }
        requestEarlierHistory()
    }

    private func requestEarlierHistory() {
        guard threadViewModel.hasEarlierHistory else { return }
        guard !isExpandingWindow else { return }
        chatFollowLayout.noteUserScroll(snapshot: threadScrollSignature)
        isChatAtBottom = false
        isExpandingWindow = true
        expansionAnchorItemID = currentThreadSnapshot.conversationItems.first?.id
        threadViewModel.loadEarlierHistory(for: task)
    }

    private func retryEarlierHistory() {
        isExpandingWindow = false
        expansionAnchorItemID = nil
        threadViewModel.retryEarlierHistory(for: task)
    }

    @ViewBuilder
    private func newActivityPill(proxy: ScrollViewProxy) -> some View {
        if !isChatAtBottom || threadViewModel.hasNewerHistory {
            ChatJumpToLatestButton(hasUnseenActivity: hasUnseenChatActivity || threadViewModel.hasNewerHistory) {
                resumeLatestHistory()
                scrollChatToBottomAfterLayout(proxy, animated: false)
            }
        }
    }

    private func resumeLatestHistory() {
        isExpandingWindow = false
        expansionAnchorItemID = nil
        isChatAtBottom = true
        chatFollowLayout.resumeFollowing()
        threadViewModel.followLatestHistory(for: task)
    }

    private func updateChatBottomState(bottomMinY: CGFloat, viewportHeight: CGFloat,
                                       followingLayoutAtMeasurement: Bool) {
        let isNowAtBottom = ChatScrollMetrics.isAtBottom(bottomMinY: bottomMinY, viewportHeight: viewportHeight)
        if !isNowAtBottom, isChatAtBottom,
           followingLayoutAtMeasurement || chatFollowLayout.shouldDeferBottomChange(
            isFollowing: !isExpandingWindow, snapshot: threadScrollSignature) { return }
        setChatBottomState(isNowAtBottom)
    }

    private func handleUserChatScroll(isAtBottom: Bool) {
        chatFollowLayout.noteUserScroll(snapshot: threadScrollSignature)
        if isAtBottom {
            chatFollowLayout.resumeFollowing()
        } else {
            shouldScrollAfterUserMessage = false
            pendingInitialChatScrollTaskID = nil
        }
        // Native user input arrives before its deferred geometry preference.
        // Pin now so a concurrent applied snapshot cannot resume auto-follow.
        setChatBottomState(isAtBottom)
    }

    private func setChatBottomState(_ isNowAtBottom: Bool) {
        let wasAtBottom = isChatAtBottom
        guard isNowAtBottom != isChatAtBottom else { return }
        isChatAtBottom = isNowAtBottom
        if isChatAtBottom && !wasAtBottom {
            chatFollowLayout.resumeFollowing()
            hasUnseenChatActivity = false
            if !isExpandingWindow { threadViewModel.followLatestHistory(for: task) }
        } else if !isChatAtBottom {
            threadViewModel.pauseFollowingLatestHistory(for: task)
        }
    }

    /// `ChatScrollRecoveryWatchdog` calls this once a parked bottom-sentinel reading
    /// (see `ChatScrollMetrics.isParkedPastContent`) has persisted past its settle
    /// delay. Logged as a warning so a real-world occurrence — the transcript having
    /// been visibly blank until this fired — is visible in `astra.log` rather than
    /// silently self-healing.
    private func recoverFromParkedScroll(proxy: ScrollViewProxy, bottomMinY: CGFloat) {
        AppLogger.audit(.chatScrollRecovered, category: "UI", taskID: task.id, fields: [
            "bottom_min_y": String(format: "%.1f", bottomMinY)
        ], level: .warning)
        PerformanceTelemetry.log(
            "chat_scroll_recovery",
            durationMilliseconds: scrollRecoveryWatchdog.settleDelayMilliseconds,
            level: .warning,
            fields: [
                "recovery": "parked_past_content",
                "task_id": PerformanceTelemetryFields.abbreviatedID(task.id),
                "snapshot_run_count": PerformanceTelemetryFields.count(currentThreadSnapshot.sortedRuns.count),
                "conversation_item_count": PerformanceTelemetryFields.count(currentThreadSnapshot.conversationItems.count)
            ],
            taskID: task.id
        )
        scrollChatToBottom(proxy, animated: false)
    }

    private func handleThreadScrollChange(
        oldSignature: TaskThreadSnapshotReadiness,
        newSignature: TaskThreadSnapshotReadiness,
        proxy: ScrollViewProxy
    ) {
        guard oldSignature != newSignature, newSignature == threadScrollSignature else { return }
        chatFollowLayout.noteSnapshotHandled(newSignature)

        if let anchorID = expansionAnchorItemID {
            expansionAnchorItemID = nil
            isExpandingWindow = false
            DispatchQueue.main.async { proxy.scrollTo(anchorID, anchor: .top) }
            return
        }

        if pendingInitialChatScrollTaskID == task.id {
            scrollChatToBottomAfterLayout(proxy, animated: false)
            shouldScrollAfterUserMessage = false
            if currentSnapshotMatchesTaskHistory {
                pendingInitialChatScrollTaskID = nil
            }
            return
        }

        if shouldScrollAfterUserMessage {
            resumeLatestHistory()
            scrollChatToBottom(proxy)
            shouldScrollAfterUserMessage = false
            return
        }

        if isChatAtBottom {
            // Double-scroll, not single: this branch also fires on the *last*
            // signature change of a turn, exactly when a streaming bubble collapses
            // into its shorter, completed presentation. A single scrollTo here can
            // be computed against the taller pre-collapse layout and land past the
            // new, shorter content once it settles — the parked-blank state
            // `scrollRecoveryWatchdog` exists to catch. Re-issuing after a layout
            // beat targets that race. User-initiated native scrolling cancels
            // both pending scrolls, so the follow never overrides the reader.
            scrollChatToBottomAfterLayout(proxy, animated: false)
            return
        }

        // A scroll-only pause rebuilds the retained window and still needs a
        // layout beat. Only changed content earns the new-activity indicator;
        // arrivals outside the pinned window are reported by hasNewerHistory.
        if newSignature.hasContentChange(from: oldSignature) {
            hasUnseenChatActivity = true
        }
    }

    private var currentSnapshotMatchesTaskHistory: Bool {
        threadViewModel.appliedSnapshotReadiness.isReady(for: task)
    }

    private func scrollChatToBottomAfterLayout(_ proxy: ScrollViewProxy, animated: Bool) {
        guard isChatAtBottom, let token = chatFollowLayout.beginFollow(snapshot: threadScrollSignature) else { return }
        scrollChatToBottom(proxy, animated: animated, following: token)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            guard isChatAtBottom, chatFollowLayout.isCurrent(token, snapshot: threadScrollSignature) else { return }
            scrollChatToBottom(proxy, animated: animated, following: token, completesFollow: true)
        }
    }

    private func scrollChatToBottom(_ proxy: ScrollViewProxy, animated: Bool = true,
                                    following token: TaskChatFollowLayoutState.Token? = nil,
                                    completesFollow: Bool = false) {
        hasUnseenChatActivity = false
        shouldScrollAfterUserMessage = false
        DispatchQueue.main.async {
            if let token, !chatFollowLayout.isCurrent(token, snapshot: threadScrollSignature) { return }
            if animated {
                withAnimation(.easeOut(duration: 0.18)) {
                    proxy.scrollTo("chatBottom", anchor: .bottom)
                }
            } else {
                proxy.scrollTo("chatBottom", anchor: .bottom)
            }
            if completesFollow, let token {
                DispatchQueue.main.async { chatFollowLayout.finish(token) }
            }
        }
    }

    private var isScheduleStatusError: Bool {
        guard let msg = currentScheduleStatusMessage else { return false }
        return msg.hasPrefix("Failed") || msg.hasPrefix("Could not") || msg.hasPrefix("Invalid")
    }

    // MARK: - Chat Bubbles

    private func chatUserBubble(
        text: String,
        timestamp _: Date,
        lifecycle: TaskTurnMessageLifecyclePresentation?
    ) -> some View {
        VStack(alignment: .trailing, spacing: 4) {
            ChatTranscriptUserBubble(
                attributedText: MarkdownTextView.markdownAttributed(text),
                style: .task,
                copyText: text
            )

            if let lifecycle, lifecycle.isVisible {
                TaskTurnMessageLifecycleChip(presentation: lifecycle)
                    .padding(.trailing, 4)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(
            lifecycle.map { "Your message: \(text). \($0.accessibilityLabel)" }
                ?? "Your message: \(text)"
        )
    }

    private func scheduleResultBubble(text: String, timestamp _: Date) -> some View {
        timelineEventRow(
            text: text,
            icon: "arrow.triangle.2.circlepath",
            tint: Stanford.poppy
        )
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Routine result: \(text)")
    }

    private func systemInfoBubble(text: String, timestamp _: Date, count: Int = 1) -> some View {
        timelineEventRow(
            text: text,
            icon: "info.circle",
            tint: Stanford.coolGrey,
            count: count
        )
        .accessibilityElement(children: .combine)
        .accessibilityLabel(count > 1 ? "System notice, repeated \(count) times: \(text)" : "System notice: \(text)")
    }

    /// System notes render as quiet, left-aligned metadata lines in the
    /// content column - no flanking rules, no truncation - so they read as
    /// part of the conversation flow instead of interrupting it.
    private func timelineEventRow(
        text: String,
        icon: String,
        tint: Color,
        count: Int = 1
    ) -> some View {
        // `.top`, not `.firstTextBaseline`: the label is selectable, so a
        // baseline-aligned HStack would live-lock the layout engine on the
        // hosted SelectionOverlay's baseline query. See the list-item case in
        // MarkdownTextView for the full explanation.
        HStack(alignment: .top, spacing: 7) {
            Image(systemName: icon)
                .font(Stanford.ui(11, weight: .medium))
                .foregroundStyle(tint)
                .frame(width: 14)
                .padding(.top, 2)
            Text(MarkdownTextView.markdownAttributed(text))
                .font(Stanford.chatMeta(12))
                .foregroundStyle(Stanford.coolGrey)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
                .tint(Stanford.link)
            if count > 1 {
                Text("\u{00D7}\(count)")
                    .font(Stanford.caption(10).weight(.semibold))
                    .foregroundStyle(Stanford.coolGrey)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(Color.primary.opacity(0.05))
                    .clipShape(Capsule())
                    .padding(.top, 1)
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 2)
        .frame(maxWidth: Stanford.chatParagraphMaxWidth, alignment: .leading)
    }

    private func recapBubble(text: String, timestamp _: Date) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "doc.text")
                .font(Stanford.body(14))
                .foregroundStyle(Stanford.paloAltoGreen)
                .frame(width: 24, height: 24)

            VStack(alignment: .leading, spacing: 6) {
                MarkdownTextView(
                    text: text,
                    maxContentWidth: Stanford.chatParagraphMaxWidth,
                    onSuggestedNextStep: isWorkspaceArchived ? nil : pursueSuggestedNextStep
                )
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.primary.opacity(0.024))
            .clipShape(RoundedRectangle(cornerRadius: Stanford.radiusMedium, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: Stanford.radiusMedium, style: .continuous)
                    .stroke(Stanford.borderSubtle, lineWidth: 1)
            )
            .overlay(alignment: .leading) {
                Capsule()
                    .fill(Stanford.paloAltoGreen.opacity(0.72))
                    .frame(width: 3)
                    .padding(.vertical, 9)
            }

            Spacer(minLength: 40)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Task recap")
    }

    private func planAssistantBubble(text: String, timestamp _: Date) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "list.bullet.clipboard")
                .font(Stanford.body(14))
                .foregroundStyle(Stanford.lagunita)
                .frame(width: 24, height: 24)

            VStack(alignment: .leading, spacing: 6) {
                MarkdownTextView(
                    text: text,
                    maxContentWidth: Stanford.chatParagraphMaxWidth,
                    onSuggestedNextStep: isWorkspaceArchived ? nil : pursueSuggestedNextStep
                )
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.primary.opacity(0.024))
            .clipShape(RoundedRectangle(cornerRadius: Stanford.radiusMedium, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: Stanford.radiusMedium, style: .continuous)
                    .stroke(Stanford.borderSubtle, lineWidth: 1)
            )
            .overlay(alignment: .leading) {
                Capsule()
                    .fill(Stanford.lagunita.opacity(0.72))
                    .frame(width: 3)
                    .padding(.vertical, 9)
            }

            Spacer(minLength: 40)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Planning response")
    }

    private func chatAgentBubble(
        run: TaskRunSnapshot,
        decisionDockVisible: Bool
    ) -> some View {
        let activity = currentThreadSnapshot.activity(for: run)
        let protocolState = currentThreadSnapshot.protocolState(for: run)
        let outputPresentation = currentThreadSnapshot.outputPresentation(for: run)
        let displayNotices = runNoticesToDisplay(activity.notices, for: run)
        let actionableNotices = displayNotices.filter { isActionableRunNotice($0, for: run) }
        let runActivityPresentation = currentThreadSnapshot.activityPresentation(for: run)
        let hasUserFacingOutput = outputPresentation.hasDisplayText && !run.hasVPNWarning
        let showsGeneratedFiles = run.id == latestRun?.id && run.status != .running && !threadViewModel.generatedFilePaths.isEmpty
        let visibleFileChangeCount = self.visibleFileChangeCount(for: run)
        let copyText = outputPresentation.hasDisplayText ? outputPresentation.displayText : (protocolState.completionSummary ?? "")
        let showResponseActions = run.status != .running
        let timeline = currentThreadSnapshot.timeline(for: run)

        return VStack(alignment: .leading, spacing: 8) {
            // What the agent said and did on the way, in order; the answer follows.
            if !timeline.isEmpty {
                RunThreadTimelineView(timeline: timeline, isLive: run.status == .running)
                    .equatable()
            }

            if hasUserFacingOutput {
                if run.status == .running {
                    StreamingAgentTextView(displayText: outputPresentation.displayText)
                } else {
                    CompletedAgentMarkdownView(
                        displayText: outputPresentation.displayText,
                        onSuggestedNextStep: isWorkspaceArchived ? nil : pursueSuggestedNextStep
                    )
                    .equatable()
                    if outputPresentation.hasMoreThanDisplayText {
                        FullResponseDisclosureView(fullText: outputPresentation.fullText)
                    }
                }
            }

            if run.completedWithoutUserFacingResult && !showsGeneratedFiles && !protocolState.hasCompletion {
                completedEmptyRunNotice()
            }

            // Generated files belong with the finished turn, not the live progress row.
            if showsGeneratedFiles {
                AgentGeneratedFilesListView(
                    listing: threadViewModel.generatedFileListing,
                    onOpen: onOpenGeneratedFile,
                    onShowAllFiles: { isShowingFilesPopover = true }
                )
            }

            if protocolState.hasCompletion {
                agentCompletionPanel(protocolState)
            }

            if run.hasVPNWarning {
                networkAccessNotice()
                if !run.output.isEmpty {
                    networkAccessTechnicalDetails(run)
                }
            }

            if run.status == .cancelled {
                runCancellationNotice(run)
            }

            ForEach(actionableNotices) { notice in
                runNoticeView(notice, prominence: .actionable)
            }

            // A finished turn states its outcome once: on the line that opens
            // its details when there is one, otherwise here.
            let showsRunDetailsLine = currentThreadSnapshot.hasVisibleActivityDetails(for: run)
                && !runDetailsLiveInDock(run, decisionDockVisible: decisionDockVisible)
            let showsFooterSummary = shouldShowRunFooterSummary(run) && !showsRunDetailsLine
            if showResponseActions || showsFooterSummary {
                HStack(spacing: 12) {
                    if showResponseActions {
                        ChatCopyButton(
                            text: copyText,
                            textWhenPressed: outputPresentation.isAnswerTooLargeToShow
                                ? { TaskConversationMarkdown.answer(for: run, in: currentThreadSnapshot) } : nil,
                            help: "Copy answer",
                            alternate: timeline.isEmpty ? nil : (
                                title: "Copy Whole Turn",
                                text: { copiedTurn(run) }
                            )
                        )

                        if visibleFileChangeCount > 0 {
                            Button {
                                isShowingFilesPopover = true
                            } label: {
                                Image(systemName: "doc.text")
                                    .font(Stanford.ui(12))
                            }
                            .buttonStyle(.plain)
                            .foregroundStyle(Stanford.coolGrey.opacity(0.7))
                            .help("\(visibleFileChangeCount) changed files")
                        }

                        if !isWorkspaceArchived {
                            Button {
                                presentForkConfirmation(from: run)
                            } label: {
                                Image(systemName: "arrow.branch").font(Stanford.ui(12))
                            }
                            .buttonStyle(.plain)
                            .foregroundStyle(Stanford.coolGrey.opacity(0.7))
                            .disabled(isCreatingFork)
                            .help(isCreatingFork ? "A fork is being created" : "Fork conversation from here")
                        }
                    }

                    if showsFooterSummary {
                        runFooterSummaryLabel(
                            run: run,
                            presentation: runActivityPresentation,
                            notices: displayNotices
                        )
                    }
                }
                .padding(.top, 2)
            }

            if showsRunDetailsLine {
                runActivityDisclosure(
                    run: run,
                    presentation: runActivityPresentation,
                    protocolState: protocolState,
                    notices: displayNotices
                )
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Agent response")
    }

    private func completedEmptyRunNotice() -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle")
                .font(Stanford.ui(12))
                .foregroundStyle(Stanford.poppy)
                .frame(width: 14)
            VStack(alignment: .leading, spacing: 2) {
                Text("Provider returned no result")
                    .font(Stanford.chatSection())
                    .foregroundStyle(Stanford.poppy)
                Text("The run finished without text output or a visible generated file. Retry this task or switch providers.")
                    .font(Stanford.chatSection())
                    .foregroundStyle(Stanford.readingText)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 1)
    }

    @ViewBuilder
    private func runFooterSummaryLabel(
        run: TaskRunSnapshot,
        presentation: RunActivityPresentation,
        notices: [TaskRunNotice]
    ) -> some View {
        if run.status == .running && run.completedAt == nil {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                Text(runFooterSummaryParts(
                    run: run,
                    presentation: presentation,
                    notices: notices,
                    now: context.date
                ).joined(separator: " · "))
                    .font(Stanford.chatMeta())
                    .foregroundStyle(Stanford.coolGrey.opacity(0.5))
                    .monospacedDigit()
            }
        } else {
            Text(runFooterSummaryParts(
                run: run,
                presentation: presentation,
                notices: notices,
                now: Date()
            ).joined(separator: " · "))
                .font(Stanford.chatMeta())
                .foregroundStyle(Stanford.coolGrey.opacity(0.5))
                .monospacedDigit()
        }
    }

    private func shouldShowRunFooterSummary(_ run: TaskRunSnapshot) -> Bool {
        run.status != .running && (run.completedAt != nil || run.tokensUsed > 0 || run.exitCode != nil || !run.stopReason.isEmpty)
    }

    private func runFooterSummaryParts(
        run: TaskRunSnapshot,
        presentation: RunActivityPresentation,
        notices: [TaskRunNotice],
        now: Date
    ) -> [String] {
        var parts = [runFooterStatusLabel(run: run, notices: notices)]
        let toolCallCount = presentation.tools.reduce(0) { $0 + $1.count }
        if toolCallCount > 0 {
            parts.append("\(toolCallCount) tool \(toolCallCount == 1 ? "call" : "calls")")
        }
        if presentation.files.count > 0 {
            parts.append("\(presentation.files.count) \(presentation.files.count == 1 ? "file" : "files")")
        }
        if run.requestUsageReconciliationPending {
            parts.append("Request usage unconfirmed")
        } else if shouldShowBudgetTokenCount(run) {
            let used = run.requestBudgetTokensUsed
            parts.append("Request budget \(Formatters.formatTokens(used))/\(Formatters.formatTokens(run.requestTokenCeiling))")
        }
        if let duration = runFooterDurationLabel(run, now: now) {
            parts.append(duration)
        }
        return parts
    }

    private func runFooterStatusLabel(run: TaskRunSnapshot, notices: [TaskRunNotice]) -> String {
        if run.status == .running {
            return RuntimeLaunchPresentation.statusLabel(run: run, events: sortedEvents) ?? "Running"
        }
        if runStoppedByPolicy(run, notices: notices) {
            return "Blocked"
        }
        if runStoppedBySystem(run, notices: notices) {
            return "Stopped"
        }
        switch run.status {
        case .completed: return TaskPresentationState.reviewPresentation(status: .completed, isClosed: false).runOutcomeLabel
        case .failed: return TaskPresentationState.failedRunLabel(stopReason: run.stopReason)
        case .cancelled: return "Cancelled"
        case .budgetExceeded: return "Over budget"
        case .timeout: return "Timed out"
        case .running: return "Running"
        }
    }

    private func runFooterDurationLabel(_ run: TaskRunSnapshot, now: Date) -> String? {
        RuntimeLaunchPresentation.durationLabel(run: run, events: sortedEvents, now: now,
            format: formatChatDuration)
    }

    private func shouldShowBudgetTokenCount(_ run: TaskRunSnapshot) -> Bool {
        guard run.requestTokenCeiling > 0, run.requestTokenCeiling != Int.max else { return false }
        let used = run.requestBudgetTokensUsed
        return run.status == .budgetExceeded || Double(used) >= Double(run.requestTokenCeiling) * 0.8
    }

    private func runActivityDisclosure(
        run: TaskRunSnapshot,
        presentation: RunActivityPresentation,
        protocolState: TaskRunProtocolState,
        notices: [TaskRunNotice]
    ) -> some View {
        // Previously the whole disclosure (including the expanded details with
        // their nested ForEach) was wrapped in TimelineView(.periodic(by: 1)),
        // so the entire subtree rebuilt every second while a run was active.
        // Only the elapsed-duration text and the live badge depend on the clock,
        // so the periodic context is now scoped to just those leaves. See the
        // UI responsiveness audit (Cluster 5).
        runActivityDisclosureContent(
            run: run,
            presentation: presentation,
            protocolState: protocolState,
            notices: notices
        )
    }

    private func runActivityDisclosureContent(
        run: TaskRunSnapshot,
        presentation: RunActivityPresentation,
        protocolState: TaskRunProtocolState,
        notices: [TaskRunNotice]
    ) -> some View {
        let isExpanded = runActivityDisclosureState.isExpanded(runID: run.id, presentation: presentation)
        let accent = runActivitySummaryColor(run: run, notices: notices)
        let title = runActivityDisclosureTitle(run: run, presentation: presentation, notices: notices)
        // Run activity counts change from persisted events, not from time.
        // Keep this summary static so the live badge is the disclosure's only
        // clock-driven leaf.
        let accessibilityParts = runActivitySummaryParts(
            run: run,
            presentation: presentation,
            notices: notices
        )

        return VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(chatStatusDisclosureAnimation) {
                    runActivityDisclosureState.toggle(runID: run.id, presentation: presentation)
                }
            } label: {
                HStack(alignment: .top, spacing: 7) {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(Stanford.ui(10))
                        .frame(
                            width: RunActivityLayout.disclosureIconHitFrame,
                            height: RunActivityLayout.disclosureIconHitFrame
                        )
                    if run.status != .running {
                        Image(systemName: runActivitySummaryIcon(run: run, notices: notices))
                            .font(Stanford.ui(12))
                            .frame(height: RunActivityLayout.disclosureIconHitFrame)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(alignment: .top, spacing: 6) {
                            // Live status messages must stay readable in full;
                            // truncating "Running github_search_prs…" hides the
                            // one thing the user is watching for.
                            Text(title)
                                .font(run.status == .running ? Stanford.chatSection() : Stanford.chatMeta(12))
                                .monospacedDigit()
                                .lineLimit(run.status == .running ? 3 : 1)
                                .fixedSize(horizontal: false, vertical: true)
                                .multilineTextAlignment(.leading)
                                .layoutPriority(1)
                            if run.status == .running {
                                TimelineView(.periodic(from: .now, by: 1)) { context in
                                    runActivityLiveBadge(run: run, now: context.date)
                                }
                                .fixedSize()
                            }
                        }
                        runActivitySummaryPartsText(
                            run: run,
                            presentation: presentation,
                            notices: notices
                        )
                    }
                    Spacer(minLength: 8)
                }
                .foregroundStyle(accent)
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .frame(
                    maxWidth: .infinity,
                    minHeight: RunActivityLayout.disclosureMinimumHitHeight,
                    alignment: .leading
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(isExpanded ? "Hide" : "Show") run activity. \(title)")
            .accessibilityValue(accessibilityParts.joined(separator: ", "))
            .accessibilityHint(isExpanded ? "Collapses run activity details" : "Shows run activity details")

            if isExpanded {
                runActivityDetails(
                    run: run,
                    presentation: presentation,
                    protocolState: protocolState
                )
                    .padding(.horizontal, 8)
                    .padding(.bottom, 5)
                    .transition(chatStatusDetailsTransition)
            }
        }
        .background(Color.primary.opacity(TaskThreadStatusChrome.runActivityBackgroundOpacity))
        .clipShape(RoundedRectangle(cornerRadius: Stanford.radiusMedium, style: .continuous))
        .transition(chatStatusBlockTransition)
    }

    /// A live run names what it is doing. A finished one states its outcome
    /// ("Completed · 24 tool calls · Ran for 2 min"): the line that opens the
    /// details is also the turn's status line.
    private func runActivityDisclosureTitle(
        run: TaskRunSnapshot,
        presentation: RunActivityPresentation,
        notices: [TaskRunNotice]
    ) -> String {
        if run.status == .running {
            let message = runtimeHealth.message.trimmingCharacters(in: .whitespacesAndNewlines)
            return message.isEmpty ? "Agent is working..." : message
        }
        return runFooterSummaryParts(run: run, presentation: presentation, notices: notices, now: Date())
            .joined(separator: " · ")
    }

    @ViewBuilder
    private func runActivitySummaryPartsText(
        run: TaskRunSnapshot,
        presentation: RunActivityPresentation,
        notices: [TaskRunNotice]
    ) -> some View {
        // A finished run's counts are in its title; this line then holds only
        // what needs attention (a warning, a permission, a stop).
        let parts = runActivitySummaryParts(
            run: run, presentation: presentation, notices: notices, includingCounts: run.status == .running
        )
        if !parts.isEmpty {
            Text(parts.joined(separator: " · "))
                .font(Stanford.chatMeta())
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .monospacedDigit()
        }
    }

    private func runActivityDetails(
        run: TaskRunSnapshot,
        presentation: RunActivityPresentation,
        protocolState: TaskRunProtocolState
    ) -> some View {
        let tabs = presentation.tabDescriptors(hasPlanItems: !protocolState.todoItems.isEmpty)
        let selectedTab = runActivityDisclosureState.selectedTab(
            runID: run.id,
            availableTabs: tabs
        )

        return VStack(alignment: .leading, spacing: 0) {
            if !presentation.approvals.isEmpty {
                RunActivityDetailSection(
                    title: presentation.approvals.count == 1 ? "Permission" : "Permissions",
                    systemImage: "hand.raised"
                ) {
                    permissionApprovalList(presentation.approvals)
                }
            }

            if !presentation.issues.isEmpty {
                RunActivityDetailSection(
                    title: presentation.issues.count == 1 ? "Issue" : "Issues",
                    systemImage: "exclamationmark.circle"
                ) {
                    ForEach(presentation.issues) { issue in
                        runIssueView(issue)
                    }
                }
            }

            if let selectedTab {
                RunActivityTabStrip(
                    tabs: tabs,
                    selectedTab: selectedTab,
                    onSelect: { tab in
                        runActivityDisclosureState.select(
                            tab,
                            runID: run.id,
                            availableTabs: tabs
                        )
                    }
                )
                .padding(.top, 2)

                Divider()

                runActivitySelectedTab(
                    selectedTab,
                    run: run,
                    presentation: presentation,
                    protocolState: protocolState
                )
                .padding(.horizontal, 9)
                .padding(.vertical, 7)
            }
        }
    }

    @ViewBuilder private func runActivitySelectedTab(
        _ selectedTab: RunActivityTab,
        run: TaskRunSnapshot,
        presentation: RunActivityPresentation,
        protocolState: TaskRunProtocolState
    ) -> some View {
        RunActivitySelectedTabView(
            selectedTab: selectedTab,
            isRunning: run.status == .running,
            presentation: presentation,
            planItems: protocolState.todoItems,
            updateHistoryAnchorID: runActivityDisclosureState.updateHistoryAnchor(runID: run.id),
            onSelectUpdateHistoryAnchor: { anchorID in
                withAnimation(chatStatusDisclosureAnimation) {
                    runActivityDisclosureState.setUpdateHistoryAnchor(anchorID, runID: run.id)
                }
            },
            onOpenFiles: { isShowingFilesPopover = true },
            toolsContent: {
                toolActivityList(presentation.tools)
            },
            policyContent: {
                if let policy = presentation.policy {
                    runPolicySummaryView(policy, for: run)
                }
            },
            logsContent: {
                VStack(alignment: .leading, spacing: 9) {
                    ForEach(presentation.technicalOutputs) { output in
                        technicalOutputView(output)
                    }
                    if !presentation.technicalOutputs.isEmpty, !presentation.stats.isEmpty {
                        Divider()
                    }
                    if !presentation.stats.isEmpty {
                        Label("Run stats", systemImage: "chart.bar")
                            .font(Stanford.chatMeta())
                            .foregroundStyle(Stanford.textTertiary)
                        factList(presentation.stats)
                    }
                }
            }
        )
    }

    private func runActivitySummaryParts(
        run: TaskRunSnapshot,
        presentation: RunActivityPresentation,
        notices: [TaskRunNotice],
        includingCounts: Bool = true
    ) -> [String] {
        var parts: [String] = []
        let toolCallCount = presentation.tools.reduce(0) { $0 + $1.count }
        let progressCount = presentation.progressMessages.count
        let approvalCount = presentation.approvals.count
        let warningCount = presentation.issues.filter { $0.severity == .warning }.count
        let issueCount = presentation.issues.filter { $0.severity == .error }.count

        if toolCallCount > 0, includingCounts {
            parts.append("\(toolCallCount) tool \(toolCallCount == 1 ? "call" : "calls")")
        }
        if progressCount > 0, includingCounts {
            parts.append("\(progressCount) progress \(progressCount == 1 ? "update" : "updates")")
        }
        if warningCount > 0 {
            parts.append("\(warningCount) \(warningCount == 1 ? "warning" : "warnings")")
        }
        if approvalCount > 0 {
            if approvalCount == 1, let approval = presentation.approvals.first {
                parts.append(approval.decision.compactAuditSummary)
            } else {
                parts.append("\(approvalCount) permissions requested")
            }
        } else if runStoppedByPolicy(run, notices: notices) {
            parts.append("stopped by policy")
        } else if runStoppedBySystem(run, notices: notices) {
            parts.append("stopped by system")
        } else if issueCount > 0 {
            parts.append("\(issueCount) \(issueCount == 1 ? "issue" : "issues")")
        }
        if presentation.files.count > 0, includingCounts {
            parts.append("\(presentation.files.count) \(presentation.files.count == 1 ? "file" : "files") changed")
        }
        if presentation.policy != nil && !parts.contains(where: { $0.contains("policy") }) {
            parts.append("policy")
        }
        if presentation.technicalOutputs.count > 0 && toolCallCount == 0 {
            parts.append("\(presentation.technicalOutputs.count) technical \(presentation.technicalOutputs.count == 1 ? "output" : "outputs")")
        }
        guard !parts.isEmpty else { return includingCounts ? [runStatusLabel(run).lowercased()] : [] }
        return Array(parts.prefix(4))
    }

    private func runActivityLiveBadge(run: TaskRunSnapshot, now: Date) -> some View {
        let elapsed = compactLiveDuration(Int(now.timeIntervalSince(run.startedAt)))

        return HStack(spacing: 4) {
            Circle()
                // "Live" plus the advancing elapsed time already communicates
                // liveness. A static dot avoids a continuous animation during
                // multi-hour runs.
                .fill(Stanford.lagunita.opacity(0.62))
                .frame(width: 4.5, height: 4.5)
            Text("Live · \(elapsed)")
                .font(Stanford.chatMeta(10))
                .foregroundStyle(Stanford.lagunita.opacity(0.9))
                .monospacedDigit()
        }
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Stanford.lagunita.opacity(0.08))
            .clipShape(Capsule())
            .overlay(
                Capsule()
                    .stroke(Stanford.lagunita.opacity(Stanford.strokeActive), lineWidth: 1)
            )
    }

    private func compactLiveDuration(_ seconds: Int) -> String {
        let clamped = max(0, seconds)
        let hours = clamped / 3_600
        let minutes = (clamped % 3_600) / 60
        let remainingSeconds = clamped % 60
        if hours > 0 {
            return "\(hours):\(String(format: "%02d", minutes)):\(String(format: "%02d", remainingSeconds))"
        }
        return "\(minutes):\(String(format: "%02d", remainingSeconds))"
    }

    private func runActivitySummaryIcon(run: TaskRunSnapshot, notices: [TaskRunNotice]) -> String {
        if run.status == .running {
            return "arrow.triangle.2.circlepath"
        }
        if notices.contains(where: { $0.type == "permission.approval.requested" }) {
            return "hand.raised"
        }
        if runStoppedByPolicy(run, notices: notices) {
            return "shield.slash"
        }
        if runStoppedBySystem(run, notices: notices) {
            return "octagon"
        }
        if notices.contains(where: { $0.type == "error" || $0.type == "budget.exceeded" }) {
            return "exclamationmark.circle"
        }
        if notices.contains(where: { $0.type == "budget.warning" }) {
            return "exclamationmark.triangle"
        }
        return "list.bullet.rectangle"
    }

    private func runActivitySummaryColor(run: TaskRunSnapshot, notices: [TaskRunNotice]) -> Color {
        if run.status == .running {
            return Stanford.lagunita
        }
        if runStoppedByPolicy(run, notices: notices) || runStoppedBySystem(run, notices: notices) {
            return Stanford.poppy
        }
        if notices.contains(where: { $0.type == "error" || $0.type == "budget.exceeded" }) {
            return Stanford.failed
        }
        if notices.contains(where: { $0.type == "budget.warning" }) {
            return Stanford.poppy
        }
        return Stanford.coolGrey
    }

    private func isActionableRunNotice(_ notice: TaskRunNotice, for run: TaskRunSnapshot) -> Bool {
        TaskRunNoticePresentationRules.shouldShowInline(notice, for: run)
    }

    private func runStoppedByPolicy(_ run: TaskRunSnapshot, notices: [TaskRunNotice]) -> Bool {
        let stopReason = run.stopReason.lowercased()
        return stopReason.contains("policy") ||
            notices.contains(where: runNoticeLooksPolicyBlocked)
    }

    private func runStoppedBySystem(_ run: TaskRunSnapshot, notices: [TaskRunNotice]) -> Bool {
        guard run.status == .failed else { return false }
        let stopReason = run.stopReason.lowercased()
        if stopReason.contains("stopped") ||
            stopReason.contains("blocked") ||
            stopReason.contains("controlled") ||
            stopReason.contains("browser") {
            return true
        }

        return notices.contains { notice in
            let payload = notice.payload.lowercased()
            return payload.contains("astra stopped") ||
                payload.contains("controlled mode") ||
                payload.contains("controlled browser") ||
                payload.contains("safe edit path") ||
                payload.contains("did not fall back")
        }
    }

    private func runNoticeLooksPolicyBlocked(_ notice: TaskRunNotice) -> Bool {
        notice.type == "error" && RunIssuePresentation.looksPolicyBlocked(notice.payload)
    }

    private func runPolicySummaryView(_ policy: PolicySummaryPresentation, for run: TaskRunSnapshot) -> some View {
        let isExpanded = expandedRunPolicyManifests.contains(run.id)
        let color = policy.badge == nil ? Stanford.coolGrey : Stanford.poppy
        return VStack(alignment: .leading, spacing: 7) {
            Button {
                withAnimation(chatStatusDisclosureAnimation) {
                    if isExpanded {
                        expandedRunPolicyManifests.remove(run.id)
                    } else {
                        expandedRunPolicyManifests.insert(run.id)
                    }
                }
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: "checkmark.shield")
                        .font(Stanford.ui(11))
                        .frame(width: 14)
                    Text(policy.title)
                        .font(Stanford.chatSection())
                        .foregroundStyle(Stanford.black)
                    Text(policy.subtitle)
                        .font(Stanford.chatMeta())
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 8)
                    if let badge = policy.badge {
                        Text(badge)
                            .font(Stanford.chatMeta(10))
                            .foregroundStyle(Stanford.poppy)
                    }
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(Stanford.ui(10))
                }
                .foregroundStyle(color)
            }
            .buttonStyle(.plain)

            if isExpanded {
                VStack(alignment: .leading, spacing: 8) {
                    factList(policy.facts)
                    if let rawPayload = policy.rawPayload, !rawPayload.isEmpty {
                        rawOutputDisclosure(rawPayload)
                    }
                }
                .transition(chatStatusDetailsTransition)
            }
        }
        .padding(.vertical, 1)
    }

    private func runIssueView(_ issue: RunIssuePresentation) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: issueIcon(issue.severity))
                    .font(Stanford.ui(12))
                    .foregroundStyle(issueColor(issue.severity))
                    .frame(width: 14)
                VStack(alignment: .leading, spacing: 2) {
                    Text(issue.title)
                        .font(Stanford.chatSection())
                        .foregroundStyle(issueColor(issue.severity))
                    Text(issue.summary)
                        .font(Stanford.chatSection())
                        .foregroundStyle(Stanford.readingText)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
                Spacer(minLength: 0)
            }
            if let rawPayload = issue.rawPayload, !rawPayload.isEmpty {
                rawOutputDisclosure(rawPayload)
                    .padding(.leading, 22)
            }
        }
        .padding(.vertical, 1)
    }

    private func technicalOutputView(_ output: TechnicalOutputPresentation) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: output.severity == .error ? "xmark.octagon" : "doc.text.magnifyingglass")
                    .font(Stanford.ui(12))
                    .foregroundStyle(issueColor(output.severity))
                    .frame(width: 14)
                VStack(alignment: .leading, spacing: 2) {
                    Text(output.title)
                        .font(Stanford.chatSection())
                        .foregroundStyle(Stanford.black)
                    if !output.summary.isEmpty {
                        Text(output.summary)
                            .font(Stanford.chatSection())
                            .foregroundStyle(Stanford.coolGrey)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                    }
                }
                Spacer(minLength: 0)
            }
            if !output.facts.isEmpty {
                factList(output.facts)
                    .padding(.leading, 22)
            }
            if !output.rawPayload.isEmpty {
                rawOutputDisclosure(output.rawPayload)
                    .padding(.leading, 22)
            }
        }
        .padding(.vertical, 1)
    }

    private func factList(_ facts: [RunFactPresentation]) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            ForEach(facts) { fact in
                HStack(alignment: .top, spacing: 8) {
                    Text(fact.title)
                        .font(Stanford.chatMeta())
                        .foregroundStyle(.secondary)
                        .frame(width: 112, alignment: .leading)
                    Text(fact.value)
                        .font(fact.isMonospaced ? Stanford.chatRaw(11) : Stanford.chatMeta())
                        .foregroundStyle(Stanford.readingText)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }

    private func rawOutputDisclosure(_ rawPayload: String, label: String = "Show raw output") -> some View {
        DisclosureGroup {
            rawOutputBlock(rawPayload)
                .padding(.top, 4)
        } label: {
            Text(label)
                .font(Stanford.chatMeta())
                .foregroundStyle(Stanford.coolGrey)
        }
        .accentColor(Stanford.coolGrey)
    }

    private func rawOutputBlock(_ rawPayload: String) -> some View {
        let displayContent = rawPayload.count > 5000 ? String(rawPayload.prefix(5000)) + "\n... (truncated)" : rawPayload
        return ScrollView(.horizontal, showsIndicators: false) {
            Text(displayContent)
                .font(Stanford.chatRaw())
                .foregroundStyle(Stanford.coolGrey)
                .lineSpacing(3)
                .textSelection(.enabled)
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity, maxHeight: 180, alignment: .leading)
        .background(Stanford.fog.opacity(0.32))
        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
    }

    private func issueColor(_ severity: RunActivitySeverity) -> Color {
        switch severity {
        case .info: Stanford.coolGrey
        case .warning: Stanford.poppy
        case .error: Stanford.failed
        }
    }

    private func issueIcon(_ severity: RunActivitySeverity) -> String {
        switch severity {
        case .info: "info.circle"
        case .warning: "exclamationmark.triangle"
        case .error: "xmark.octagon"
        }
    }

    private func policyColor(_ level: AgentPolicyLevel) -> Color {
        switch level {
        case .locked: Stanford.failed
        case .review: Stanford.paloAltoGreen
        case .build: Stanford.lagunita
        case .network: Stanford.sky
        case .autonomous: Stanford.lagunita
        case .custom: Stanford.plum
        }
    }

    private func runNoticeView(
        _ notice: TaskRunNotice,
        prominence: RunNoticeProminence
    ) -> some View {
        let presentation = runNoticePresentation(for: notice)
        // Single source of truth with the run-details disclosure: the banner
        // shows the issue's summary and raw payload, and the disclosure no
        // longer repeats them.
        let issue = RunIssuePresentation(notice: notice)
        let body = issue.summary
        // Error banners are the run's only visible explanation; they stay
        // expanded with no collapse affordance. Warnings remain collapsible.
        let isCollapsible = prominence == .actionable && !TaskRunNoticePresentationRules.rendersFixedExpanded(notice)
        let isExpanded = !isCollapsible || expandedRunNotices.contains(notice.id)
        let rawDetail = isExpanded ? issue.rawPayload : nil
        let strokeOpacity = prominence == .actionable ? Stanford.strokeActive : Stanford.strokeRest

        return VStack(alignment: .leading, spacing: isExpanded ? 6 : 0) {
            if isCollapsible {
                Button {
                    withAnimation(.easeInOut(duration: 0.16)) {
                        if isExpanded {
                            expandedRunNotices.remove(notice.id)
                        } else {
                            expandedRunNotices.insert(notice.id)
                        }
                    }
                } label: {
                    runNoticeTitleRow(
                        presentation: presentation,
                        showsChevron: true,
                        isExpanded: isExpanded
                    )
                }
                .buttonStyle(.plain)
            } else {
                runNoticeTitleRow(
                    presentation: presentation,
                    showsChevron: false,
                    isExpanded: true
                )
            }

            if isExpanded {
                runNoticeDetailBody(body: body, rawDetail: rawDetail)
                    .padding(.leading, isCollapsible ? 32 : 24)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, isExpanded ? 8 : 7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(TaskThreadStatusChrome.runNoticeBackgroundOpacity))
        .clipShape(RoundedRectangle(cornerRadius: Stanford.radiusMedium, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Stanford.radiusMedium, style: .continuous)
                .stroke(presentation.color.opacity(strokeOpacity), lineWidth: 1)
        )
        .overlay(alignment: .leading) {
            Capsule()
                .fill(presentation.color.opacity(prominence == .actionable ? 0.72 : 0.46))
                .frame(width: 3)
                .padding(.vertical, 8)
                .padding(.leading, 1)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(runNoticeAccessibilityLabel(
            title: presentation.title,
            body: body,
            isCollapsible: isCollapsible,
            isExpanded: isExpanded
        ))
    }

    private func permissionApprovalList(_ approvals: [RuntimePermissionApprovalNoticePresentation]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(approvals) { approval in
                VStack(alignment: .leading, spacing: 5) {
                    // `.top` (not `.firstTextBaseline`): a baseline-aligned HStack that can hold selectable
                    // `Text` live-locks SwiftUI's layout engine. Keep `.top`. See MarkdownTextView in TaskMainView.
                    HStack(alignment: .top, spacing: 7) {
                        Image(systemName: "hand.raised")
                            .font(Stanford.ui(11))
                            .foregroundStyle(Stanford.coolGrey.opacity(0.82))
                            .frame(width: 16)
                        Text(approval.decision.compactAuditSummary)
                            .font(Stanford.chatSection())
                            .foregroundStyle(Stanford.readingText)
                            .lineLimit(1)
                        Spacer(minLength: 8)
                    }

                    Text(approval.decision.scope)
                        .font(Stanford.chatMeta())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .padding(.leading, 23)

                    if let rawPayload = approval.rawPayload {
                        rawOutputDisclosure(rawPayload, label: "Show permission details")
                            .padding(.leading, 23)
                    }
                }
            }
        }
    }

    private func runNoticeTitleRow(
        presentation: (title: String, icon: String, color: Color),
        showsChevron: Bool,
        isExpanded: Bool
    ) -> some View {
        HStack(spacing: 7) {
            if showsChevron {
                Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                    .font(Stanford.ui(10))
                    .foregroundStyle(presentation.color.opacity(0.82))
                    .frame(width: 12)
            }

            Image(systemName: presentation.icon)
                .font(Stanford.ui(12))
                .foregroundStyle(presentation.color)
                .frame(width: 16)

            Text(presentation.title)
                .font(Stanford.chatSection())
                .foregroundStyle(presentation.color)

            Spacer(minLength: 8)
        }
        .contentShape(Rectangle())
    }

    private func runNoticeDetailBody(body: String, rawDetail: String?) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(body)
                .font(Stanford.chatSection())
                .foregroundStyle(Stanford.readingText)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)

            if let rawDetail {
                rawOutputDisclosure(rawDetail)
                    .padding(.top, 2)
            }
        }
    }

    private func runNoticeAccessibilityLabel(
        title: String,
        body: String,
        isCollapsible: Bool,
        isExpanded: Bool
    ) -> String {
        guard isCollapsible else { return "\(title). \(body)" }
        return isExpanded ? "\(title). \(body)" : "\(title). Collapsed. Expand for details."
    }

    private func runNoticesToDisplay(_ notices: [TaskRunNotice], for run: TaskRunSnapshot) -> [TaskRunNotice] {
        TaskRunNoticePresentationRules.displayed(notices, for: run)
    }

    private func networkAccessNotice() -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "lock.shield")
                .font(Stanford.ui(17))
                .foregroundStyle(Stanford.statusInfo)
                .frame(width: 24, height: 24)

            VStack(alignment: .leading, spacing: 8) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Network access needed")
                        .font(Stanford.chatSection())
                        .foregroundStyle(Stanford.readingText)
                    Text("This task needs your organization's network. Connect to VPN, then retry.")
                        .font(Stanford.chatMeta(13))
                        .foregroundStyle(Stanford.readingText)
                        .lineSpacing(Stanford.chatCompactLineSpacing)
                }

                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 6) {
                        networkAccessStep("Connect VPN", systemImage: "checkmark.shield")
                        networkAccessStep("Press Retry", systemImage: "arrow.clockwise")
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        networkAccessStep("Connect VPN", systemImage: "checkmark.shield")
                        networkAccessStep("Press Retry", systemImage: "arrow.clockwise")
                    }
                }
            }

            Spacer(minLength: 8)
        }
        .padding(12)
        .background(Stanford.statusInfo.opacity(0.08))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(Stanford.statusInfo.opacity(Stanford.strokeActive), lineWidth: 1)
        )
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Network access needed. Connect to VPN, then retry.")
        .transition(chatStatusBlockTransition)
    }

    private func networkAccessStep(_ title: String, systemImage: String) -> some View {
        Label(title, systemImage: systemImage)
            .font(Stanford.chatMeta())
            .foregroundStyle(Stanford.statusInfo)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(Stanford.statusInfo.opacity(0.10))
            .clipShape(Capsule())
    }

    private func networkAccessTechnicalDetails(_ run: TaskRunSnapshot) -> some View {
        let isExpanded = expandedRunNetworkDetails.contains(run.id)
        let presentation = NetworkAccessTechnicalDetailsPresentation(output: run.output)
        return VStack(alignment: .leading, spacing: 8) {
            Button {
                withAnimation(chatStatusDisclosureAnimation) {
                    if isExpanded {
                        expandedRunNetworkDetails.remove(run.id)
                    } else {
                        expandedRunNetworkDetails.insert(run.id)
                    }
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(Stanford.ui(10))
                    Text("Technical details")
                        .font(Stanford.chatSection())
                    Spacer(minLength: 8)
                    Text(presentation.subtitle)
                        .font(Stanford.chatMeta())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .foregroundStyle(Stanford.coolGrey)
            }
            .buttonStyle(.plain)

            if isExpanded {
                VStack(alignment: .leading, spacing: 10) {
                    Text(presentation.summary)
                        .font(Stanford.chatMeta(12))
                        .foregroundStyle(Stanford.readingText)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)

                    if !presentation.facts.isEmpty {
                        factList(presentation.facts)
                    }

                    HStack(spacing: 10) {
                        Button {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(presentation.copyText, forType: .string)
                        } label: {
                            Label("Copy diagnostics", systemImage: "doc.on.doc")
                                .font(Stanford.chatMeta())
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(Stanford.statusInfo)
                        .help("Copy parsed diagnostics and the raw provider response")

                        Spacer(minLength: 0)
                    }

                    rawOutputDisclosure(presentation.rawPayload, label: "Show raw provider response")
                }
                .padding(10)
                .background(Stanford.fog.opacity(0.28))
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .transition(chatStatusDetailsTransition)
            }
        }
        .transition(chatStatusBlockTransition)
    }

    private func runNoticePresentation(for notice: TaskRunNotice) -> (title: String, icon: String, color: Color) {
        switch notice.type {
        case "budget.warning":
            ("Budget warning", "exclamationmark.triangle", Stanford.poppy)
        case "budget.exceeded":
            ("Budget exceeded", "xmark.octagon", Stanford.failed)
        case "permission.approval.requested":
            ("Permission requested", "hand.raised", Stanford.coolGrey)
        case "astra.permission_summary":
            ("Permission summary", "checkmark.shield", Stanford.coolGrey)
        case "error":
            runNoticeLooksPolicyBlocked(notice)
                ? ("Policy blocked this run", "shield.slash", Stanford.failed)
                : ("Run stopped", "xmark.octagon", Stanford.failed)
        default:
            ("Notice", "info.circle", Stanford.coolGrey)
        }
    }

    private var pendingApprovalSurfaceSummary: String {
        if let payload = latestRuntimePermissionRequestPayload {
            return RuntimePermissionApprovalText(payload: payload).compactSummary
        }
        return "\(task.resolvedRuntimeID.displayName) needs one-time permission before it can continue."
    }

    private func budgetWarningBody(for payload: String) -> String {
        let lower = payload.lowercased()
        if lower.contains("launch estimate") {
            return "This task may use more budget than expected. ASTRA continued because budget enforcement is set to warning mode."
        }
        if lower.contains("warning mode") || lower.contains("warning only") {
            return "This task has used more budget than expected. ASTRA kept it running because budget enforcement is set to warning mode."
        }
        return "This task may use more budget than expected. ASTRA continued because budget enforcement is set to warning mode."
    }

    private func providerErrorBody(for payload: String) -> String {
        let lower = payload.lowercased()
        if lower.contains("exited with code") || lower.contains("failed before astra received") {
            return "The provider stopped before returning a visible response. Retry the task or open run details for the technical output."
        }
        if payload.isEmpty {
            return "The provider stopped unexpectedly. Retry the task or open run details for diagnostics."
        }
        return String(payload.prefix(220))
    }

    private func agentPlanPanel(items: [TaskProtocolTodoItem]) -> some View {
        let completedCount = items.filter(\.isDone).count
        let totalCount = items.count
        let progress = totalCount == 0 ? "No steps" : "\(completedCount)/\(totalCount) complete"

        return VStack(alignment: .leading, spacing: 8) {
            Button {
                withAnimation(chatStatusDisclosureAnimation) {
                    isAgentPlanExpanded.toggle()
                }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: isAgentPlanExpanded ? "chevron.down" : "chevron.right")
                        .font(Stanford.ui(10))
                        .frame(width: 12)
                    Image(systemName: "checklist")
                        .font(Stanford.ui(12))
                    Text("Plan")
                        .font(Stanford.chatSection())
                    Text(progress)
                        .font(Stanford.chatMeta())
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 8)
                    if completedCount == totalCount, totalCount > 0 {
                        Image(systemName: "checkmark.circle.fill")
                            .font(Stanford.ui(11))
                            .foregroundStyle(Stanford.paloAltoGreen)
                    }
                }
                .foregroundStyle(Stanford.coolGrey)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isAgentPlanExpanded {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(items) { item in
                        agentPlanItemRow(item)
                    }
                }
                .padding(.top, 2)
                .transition(chatStatusDetailsTransition)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Stanford.fog.opacity(0.65))
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(Stanford.borderRest, lineWidth: 1)
        )
        .transition(chatStatusBlockTransition)
    }

    private func agentPlanItemRow(_ item: TaskProtocolTodoItem) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: item.isDone ? "checkmark.circle.fill" : "circle")
                .font(Stanford.ui(12))
                .foregroundStyle(item.isDone ? Stanford.paloAltoGreen : Stanford.coolGrey)
                .frame(width: 14, height: 16)
            Text(item.text)
                .font(Stanford.chatMeta(13))
                .foregroundStyle(item.isDone ? Stanford.coolGrey : Stanford.black)
                .strikethrough(item.isDone, color: Stanford.coolGrey)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
    }

    /// What the agent reported when it finished, as part of the conversation:
    /// its summary as text and its own statement of how it checked, as a grey
    /// line. No panel: the answer above is the message, this is its footnote.
    private func agentCompletionPanel(_ state: TaskRunProtocolState) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if let summary = state.completionSummary {
                Text(summary)
                    .font(Stanford.chatBody(15))
                    .foregroundStyle(Stanford.readingText)
                    .lineSpacing(Stanford.chatCompactLineSpacing)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            if let verifiedBy = state.verifiedBy, !verifiedBy.isEmpty {
                HStack(alignment: .top, spacing: 7) {
                    Image(systemName: "checkmark.seal")
                        .font(Stanford.ui(11, weight: .medium))
                        .frame(width: 14)
                        .padding(.top, 2)
                    Text("Verified by \(verifiedBy)")
                        .font(Stanford.chatMeta(12))
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
                .foregroundStyle(Stanford.coolGrey)
            }
        }
        .frame(maxWidth: Stanford.chatParagraphMaxWidth, alignment: .leading)
        .accessibilityIdentifier("AgentCompletionNote")
    }

    private func runCancellationNotice(_ run: TaskRunSnapshot) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "xmark.circle.fill")
                .font(Stanford.ui(13))
                .foregroundStyle(Stanford.coolGrey)
            VStack(alignment: .leading, spacing: 2) {
                Text(run.stopReason == "app_restarted" ? "Run interrupted" : "Run cancelled")
                    .font(Stanford.chatSection())
                    .foregroundStyle(Stanford.black)
                Text(run.stopReason == "app_restarted"
                     ? "ASTRA restarted before this run could finish. The preserved tool output below is from before the interruption."
                    : "This run stopped before completion. Any preserved tool output below is partial.")
                    .font(Stanford.chatMeta())
                    .foregroundStyle(Stanford.coolGrey)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(Stanford.fog.opacity(0.55))
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    @ViewBuilder
    private func toolActivityList(_ tools: [ToolActivityPresentation]) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            ForEach(tools) { item in
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Image(systemName: toolIcon(item.toolName))
                            .font(Stanford.ui(11))
                            .foregroundStyle(Stanford.coolGrey)
                            .frame(width: 14)
                        Text(item.toolName)
                            .font(Stanford.chatSection())
                            .foregroundStyle(Stanford.black)
                        Text(item.countLabel)
                            .font(Stanford.chatMeta())
                            .foregroundStyle(Stanford.coolGrey)
                        Spacer(minLength: 0)
                    }
                    if let detail = item.detail, !detail.isEmpty {
                        HStack(alignment: .top, spacing: 8) {
                            if let detailLabel = item.detailLabel {
                                Text(detailLabel)
                                    .font(Stanford.chatMeta())
                                    .foregroundStyle(.secondary)
                                    .frame(width: 70, alignment: .leading)
                            }
                            Text(detail)
                                .font(item.detailKind == .command ? Stanford.chatRaw(11) : Stanford.chatMeta())
                                .foregroundStyle(Stanford.coolGrey)
                                .fixedSize(horizontal: false, vertical: true)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .padding(.leading, 20)
                    }
                    if item.rawPayloads.count > 1 {
                        rawOutputDisclosure(item.rawPayloads.joined(separator: "\n"))
                            .padding(.leading, 20)
                    }
                }
                .padding(.vertical, 1)
            }
        }
    }

    private func toolIcon(_ name: String) -> String {
        switch name {
        case "Read": return "doc.text"
        case "Write": return "doc.badge.plus"
        case "Edit", "MultiEdit": return "pencil"
        case "Bash", "Shell": return "terminal"
        case "Glob": return "magnifyingglass"
        case "Grep": return "text.magnifyingglass"
        case "Agent": return "person.2"
        case "Validation tests": return "checkmark.seal"
        case "AI self-check": return "sparkles"
        case "Workspace isolation": return "square.dashed.inset.filled"
        default: return "wrench"
        }
    }

    private func runStatusLabel(_ run: TaskRunSnapshot) -> String {
        switch run.status {
        case .completed: return "Completed"
        case .failed: return TaskPresentationState.failedRunLabel(stopReason: run.stopReason)
        case .cancelled: return "Cancelled"
        case .budgetExceeded: return "Budget exceeded"
        case .running: return "Running"
        case .timeout: return "Timed out"
        }
    }

    // MARK: - Chat Thread

    private var sortedEvents: [TaskEventSnapshot] {
        currentThreadSnapshot.sortedEvents
    }

    private var latestRun: TaskRunSnapshot? {
        currentThreadSnapshot.latestRun
    }

    private var taskReviewPresentation: TaskReviewPresentation {
        TaskPresentationState.reviewPresentation(status: task.status, isClosed: task.isDone)
    }

    private var isReplyAvailable: Bool { task.status != .running && !isWorkspaceArchived }

    private var taskDecisionDockPresentation: TaskDecisionDockPresentation? {
        guard !isWorkspaceArchived else { return nil }
        let permission = runtimePermissionState
        // Cached: answering this reads the owner journal, one receipt per
        // retained turn. Refreshed from `TaskMainViewRecoveryJournal.swift`.
        let recoveryBlockMessage = recoveryJournalProjection.blockedMessage
        let timeoutRecoveryRunID = latestRun?.stopReason == TaskRunStopReason.providerRunWallClockExceeded.rawValue
            ? latestRun?.id : nil
        // Preserve a live permission decision, but keep Cancel request
        // reachable when an older disconnected execution blocks this message.
        if let waitingPresentation = RuntimeRecoveryPresentation.queuedRequestDock(
            taskTurnWaitingDockPresentation,
            hasOpenApprovalRequest: permission.hasOpenApprovalRequest,
            blockedMessage: recoveryBlockMessage, isLaunchGate: providerRecoveryAlternative != nil,
            timeoutRecoveryRunID: timeoutRecoveryRunID
        ) {
            return waitingPresentation
        }
        let reviewInput = PendingTaskReviewSnapshotInput(
            task: task, snapshot: currentThreadSnapshot,
            deliveredRequestFollowUpRunID: decisionOutcomeCache.deliveredRequestFollowUpRunID,
            artifactRequirement: deliverableIntentMemo.requiresArtifact(for: task)
        )
        let pendingReview = permission.hasOpenApprovalRequest
            ? PendingTaskReviewState.none : PendingTaskReviewPolicy.reviewState(for: reviewInput)
        return TaskDecisionDockContextBuilder.build(TaskDecisionDockContextBuilder.Input(
            status: task.status,
            isClosed: task.isDone,
            review: taskReviewPresentation,
            mission: missionControlPresentation,
            verification: currentVerificationPresentation,
            pendingReviewState: pendingReview,
            runtimePermission: permission,
            hasApprovedPermissionContinuation: LegacyApprovedPermissionContinuation.isAvailable(task: task),
            hasGitPublishRequest: shouldOfferGitPublishReview,
            githubReviewPath: decisionOutcomeCache.githubReviewPath,
            pendingConnectorMutationTargets: decisionOutcomeCache.pendingConnectorMutationTargets,
            executableApprovedPlan: executableApprovedPlan,
            skipPermissions: taskSkipPermissions,
            planExecutionMode: planCheckpointExecutionMode,
            canOpenPlan: onOpenPlan != nil,
            isPlanCanvasVisible: isPlanCanvasVisible,
            canRunApprovedPlan: TaskApprovedPlanRunCommand.isEnabled(for: task, hasQueue: taskQueue != nil),
            latestRunHasNoUsableResult: pendingReview.dismissalReason == .noUsableResult || pendingReview.dismissalReason == .missingRequiredArtifact,
            completedTaskNeedsArtifactAttention: PendingTaskReviewPolicy.completedTaskNeedsArtifactAttention(reviewInput),
            canCancel: onCancelTask != nil,
            canRun: onRunTask != nil,
            canApprove: onApproveTask != nil,
            canRetry: onRetryTask != nil,
            canResume: (task.hasProviderSession || LegacyApprovedPermissionContinuation.isAvailable(task: task)) && onResumeTask != nil,
            canReportProblem: onReportProblem != nil,
            canToggleDone: canToggleTaskDoneFromDecisionDock,
            hasProviderSession: task.hasProviderSession,
            failureReason: failureReason,
            launchBlock: TaskRunStopEvidence.launchBlock(events: sortedEvents, runID: latestRun?.id),
            repair: TaskRunStopEvidence.presentationRepair(events: sortedEvents, runID: latestRun?.id, task: task),
            containerCredentialQuestion: TaskRunStopEvidence.containerCredentialQuestion(events: sortedEvents, runID: latestRun?.id),
            artifactPaths: taskDecisionArtifactPaths,
            extraDetails: taskDecisionExtraDetails,
            recoveryBlockMessage: recoveryBlockMessage,
            timeoutRecoveryRunID: timeoutRecoveryRunID,
            providerRecoveryAlternative: providerRecoveryAlternative
        ))
    }

    private var providerRecoveryAlternative: TaskDecisionDockPresentation.ProviderRecoveryAlternative? {
        TaskComposerCoordinator.providerRecoveryAlternative(
            retryableBlockedRun: recoveryJournalProjection.retryableBlockedRun, latestRun: latestRun,
            recentRuns: currentThreadSnapshot.sortedRuns, readinessStates: runtimeReadinessStates)
    }

    /// Cached: `body` resolves the decision dock once per pass, including the
    /// pass a keystroke in the composer triggers, and the walk behind this list
    /// costs O(artifacts) syscalls. Refreshed from
    /// `TaskMainViewDecisionArtifacts.swift`; the cost is written up at
    /// `TaskDecisionArtifactPathFilter`.
    private var taskDecisionArtifactPaths: [String] {
        decisionArtifactPathsCache
    }

    private var taskDecisionExtraDetails: [TaskDecisionDockDetail] {
        var details = TaskDecisionDockContextBuilder.extraDetails(TaskDecisionDockContextBuilder.ExtraDetailsInput(
            status: task.status,
            runtimeHealth: runtimeHealth,
            shouldShowPendingApprovalStatus: shouldShowPendingApprovalStatus,
            hasRuntimePermissionRequest: hasOpenRuntimePermissionApprovalRequest,
            pendingApprovalStatusDetail: pendingApprovalStatusDetail,
            isCreatingScheduleForCurrentTask: isCreatingScheduleForCurrentTask,
            isGeneratingRecap: isGeneratingRecap,
            recapStatusMessage: recapStatusMessage,
            currentScheduleStatusMessage: currentScheduleStatusMessage,
            isScheduleStatusError: isScheduleStatusError
        ))
        if [.cancelled, .failed, .pendingUser].contains(task.status),
           let terminal = RuntimeLaunchPresentation.terminalDetail(run: latestRun, events: sortedEvents) {
            details.insert(terminal, at: 0)
        }
        return details
    }

    private var composerTaskStatusOverride: ComposerTaskStatusPresentation? {
        if task.status == .failed, let run = latestRun {
            let activity = currentThreadSnapshot.activity(for: run)
            let notices = runNoticesToDisplay(activity.notices, for: run)

            if runStoppedByPolicy(run, notices: notices) {
                return ComposerTaskStatusPresentation(
                    label: "Blocked",
                    icon: "shield.slash",
                    color: Stanford.poppy,
                    help: "ASTRA stopped this run because the requested action is outside the current policy."
                )
            }

            if runStoppedBySystem(run, notices: notices) {
                return ComposerTaskStatusPresentation(
                    label: "Stopped",
                    icon: "octagon",
                    color: Stanford.poppy,
                    help: "ASTRA stopped this run before the agent could safely continue. Fix the setup or retry with a narrower request."
                )
            }
        }

        return composerTaskStatusPresentation(from: taskReviewPresentation)
    }

    private func composerTaskStatusPresentation(from review: TaskReviewPresentation) -> ComposerTaskStatusPresentation? {
        guard let label = review.composerLabel,
              let icon = review.composerIcon,
              let help = review.composerHelp else { return nil }
        return ComposerTaskStatusPresentation(
            label: label,
            icon: icon,
            color: reviewColor(for: review.tone),
            help: help
        )
    }

    private func reviewColor(for tone: TaskReviewTone) -> Color {
        switch tone {
        case .quiet:
            return Stanford.coolGrey
        case .attention:
            return Stanford.poppy
        case .failed:
            return Stanford.failed
        case .closed:
            return Stanford.paloAltoGreen
        }
    }

    var isFinished: Bool {
        [.completed, .pendingUser, .failed, .budgetExceeded, .cancelled].contains(task.status)
    }

    // (Activity tab removed — run activity is summarized inline in agent response bubbles)

    // MARK: - Result Helpers

    private var resultIcon: String {
        switch task.status {
        case .completed: return "checkmark.circle.fill"
        case .pendingUser: return "person.crop.circle.badge.questionmark"
        case .failed, .budgetExceeded: return "exclamationmark.circle.fill"
        case .cancelled: return "stop.circle.fill"
        default: return "circle.fill"
        }
    }

    private var resultColor: Color {
        switch task.status {
        case .completed: return Stanford.paloAltoGreen
        case .pendingUser: return Stanford.poppy
        case .failed, .budgetExceeded: return Stanford.failed
        case .cancelled: return Stanford.coolGrey
        default: return Stanford.lagunita
        }
    }

    private var resultTitle: String {
        switch task.status {
        case .completed: return TaskPresentationState.reviewPresentation(status: task.status, isClosed: task.isDone).runOutcomeLabel
        case .pendingUser: return TaskPresentationState.reviewPresentation(status: task.status, isClosed: task.isDone).runOutcomeLabel
        case .failed: return TaskPresentationState.reviewPresentation(status: task.status, isClosed: task.isDone).runOutcomeLabel
        case .budgetExceeded: return TaskPresentationState.reviewPresentation(status: task.status, isClosed: task.isDone).runOutcomeLabel
        case .cancelled: return TaskPresentationState.reviewPresentation(status: task.status, isClosed: task.isDone).runOutcomeLabel
        default: return "Result"
        }
    }

    private var failureReason: String {
        TaskFailureReasonPresentation.reason(
            errorPayloads: sortedEvents.filter { $0.type == "error" }.map(\.payload),
            latestExitCode: latestRun?.exitCode
        )
    }

    // MARK: - Composer

    // These read the live draft. Call them from actions, or from inside a
    // `TaskComposerTextReader`, never directly from `body`.

    private var hasInput: Bool {
        TaskComposerCoordinator.hasInput(messageText: composerDraft.text, attachedFiles: attachedFiles)
    }

    private var showSlashMenu: Bool {
        TaskComposerCoordinator.shouldShowSlashMenu(messageText: composerDraft.text)
    }

    private var visibleSlashOptions: [TaskComposerSlashOption] {
        TaskComposerCoordinator.visibleSlashOptions(messageText: composerDraft.text)
    }

    /// Icon / color / title / subtitle metadata for a slash option id.
    private static func slashOptionMeta(_ id: TaskComposerSlashCommandID) -> (icon: String, color: Color, title: String, subtitle: String) {
        switch id {
        case .remember:
            return ("text.badge.checkmark", Stanford.lagunita, "Add Memory", "Save a fact to this workspace's memory")
        case .routine:
            return ("arrow.triangle.2.circlepath", Stanford.poppy, "Create Routine", "Automate this task on a recurring cadence")
        case .mcp:
            return ("server.rack", Stanford.lagunita, "Install MCP", "Review an MCP package, command, URL, or server JSON")
        case .recap:
            return ("doc.text", Stanford.paloAltoGreen, "Recap Task", "Summarize progress so you can pause and resume later")
        }
    }

    private func selectSlashOption() {
        let opts = visibleSlashOptions
        guard !opts.isEmpty else { return }
        let idx = min(composerDraft.slashSelectedIndex, opts.count - 1)
        selectSlashOption(opts[idx])
    }

    /// Commands that take no argument execute immediately on selection.
    /// Commands that take args just fill the composer so the user can type.
    private func selectSlashOption(_ opt: TaskComposerSlashOption) {
        composerDraft.text = opt.command
        if opt.executesImmediately {
            sendMessage()
        }
    }

    private func loadSSHConnections() {
        guard let workspace = task.workspace, !workspace.primaryPath.isEmpty else {
            sshConnections = []
            return
        }
        sshConnections = SSHConnectionManager.load(workspacePath: workspace.primaryPath)
    }

    private var runtimePermissionState: TaskRuntimePermissionState {
        TaskRuntimePermissionState.build(task: task)
    }

    private var hasOpenRuntimePermissionApprovalRequest: Bool {
        runtimePermissionState.hasOpenApprovalRequest
    }

    private var latestRuntimePermissionRequestPayload: String? {
        runtimePermissionState.latestRequestPayload
    }

    private var pendingRuntimePermissionDecision: RuntimePermissionDecisionPresentation? {
        runtimePermissionState.decision
    }

    private var latestRuntimePermissionTaskScopedGrants: [PermissionGrant] {
        runtimePermissionState.taskScopedGrants
    }

    private var canApproveSimilarRuntimePermissionForTask: Bool {
        runtimePermissionState.canApproveSimilarForTask
    }

    private var composerPlaceholder: String {
        switch task.status {
        case .queued: return "Type to refine this task (moves back to draft)..."
        case .completed: return "Ask a follow-up question..."
        case .pendingUser: return "Send a message to continue..."
        default: return "Send a message..."
        }
    }

    @ViewBuilder
    private func taskDecisionDock(_ presentation: TaskDecisionDockPresentation) -> some View {
        TaskDecisionDockView(
            presentation: presentation,
            isExpanded: $isTaskDecisionDetailsExpanded,
            onAction: handleTaskDecisionDockAction,
            onOpenDiagnostics: diagnosticFileCount > 0 ? { openDiagnosticsInOwnView() } : nil,
            extendedDetails: { dockExtendedRunDetails }
        )
        .onAppear {
            deferTaskViewMutation {
                isTaskDecisionDetailsExpanded = false
            }
        }
        .onChange(of: presentation.id) { _, _ in
            deferTaskViewMutation {
                isTaskDecisionDetailsExpanded = false
            }
        }
    }

    /// The full run-activity sections for EVERY run, newest first, shown
    /// inside the dock's Details popover — the single run inspector. Multi-run
    /// threads get a compact header above each run so an older blocked run's
    /// policy/stats stay reachable after a retry completes.
    @ViewBuilder
    private var dockExtendedRunDetails: some View {
        let inspectableRuns = currentThreadSnapshot.sortedRuns
            .enumerated()
            .filter { currentThreadSnapshot.hasVisibleActivityDetails(for: $0.element) }
            .reversed()
        ForEach(Array(inspectableRuns), id: \.element.id) { entry in
            VStack(alignment: .leading, spacing: 6) {
                if inspectableRuns.count > 1 {
                    Label(
                        "Run \(entry.offset + 1) · \(runStatusLabel(entry.element))",
                        systemImage: "arrow.triangle.2.circlepath"
                    )
                    .font(Stanford.caption(11).weight(.semibold))
                    .foregroundStyle(.secondary)
                }
                runActivityDetails(
                    run: entry.element,
                    presentation: currentThreadSnapshot.activityPresentation(for: entry.element),
                    protocolState: currentThreadSnapshot.protocolState(for: entry.element)
                )
            }
        }
    }

    private func runDetailsLiveInDock(_ run: TaskRunSnapshot, decisionDockVisible: Bool) -> Bool {
        TaskRunNoticePresentationRules.detailsLiveInDock(
            runStatus: run.status,
            dockVisible: decisionDockVisible
        )
    }

    /// Diagnostics open inside ASTRA: every text diagnostic loads as a tab in
    /// the Files shelf viewer. The header index popover is only the fallback
    /// when no shelf-viewable diagnostics exist (or the shelf is unavailable).
    private func openDiagnosticsInOwnView() {
        Task {
            await recomputeDiagnosticFileGroups()
            let allItems = diagnosticFileGroupsCache.flatMap(\.items)
            let shelfItems = allItems.filter {
                TaskGeneratedFiles.shelfDestination(for: $0.path) == .files
            }
            // Only open directly when EVERY diagnostic is a Files-shelf text
            // file. Mixed destinations (.sql/.html route to other shelves),
            // nothing viewable, or no shelf fall back to the index popover,
            // which lists every diagnostic and opens each row in-app; opening
            // only the Files subset would strand the rest with the header
            // chip hidden.
            guard let onOpenGeneratedFile,
                  canOpenGeneratedFileInShelf(.files),
                  !shelfItems.isEmpty,
                  shelfItems.count == allItems.count else {
                isShowingDiagnosticsPopover = true
                return
            }
            for item in shelfItems {
                onOpenGeneratedFile(item.path)
            }
        }
    }

    private func handleTaskDecisionDockAction(_ action: TaskDecisionDockAction) {
        guard !isWorkspaceArchived else { return }
        switch action.kind {
        case .stop:
            onCancelTask?(task)
        case .stopRun:
            taskQueue?.stopActiveRun(task: task, modelContext: modelContext)
        case .reviewWorkspaceContinuation:
            guard let requestID = action.payload.flatMap(UUID.init), let taskQueue else { return }
            TaskWorkspaceContinuationPrompt.present(task: task, requestID: requestID,
                queue: taskQueue, context: modelContext)
        case .cancelTurnRequest:
            guard let requestID = action.payload.flatMap(UUID.init) else { return }
            taskQueue?.cancelTurnRequest(id: requestID, workspace: task.workspace, modelContext: modelContext)
        case .allowOnce, .approveResult, .dismissReview:
            onApproveTask?(task)
        case .allowSimilar:
            approveSimilarRuntimePermissionForTask()
        case .reviewGitPublish:
            prepareGitPublishProposal()
        case .reviewGitHubReview:
            guard decisionOutcomeCache.githubReviewPath != nil else { return }
            githubReviewPublication.prepare(
                task: task,
                filePaths: decisionArtifactPathsCache,
                modelContext: modelContext
            )
        case .reviewConnectorMutation:
            connectorMutationReview.prepare(task: task, modelContext: modelContext)
        case .approveCorrection:
            if let id = action.payload { approveMissionCorrection(id) }
        case .createCorrectionTask:
            if let id = action.payload { createMissionCorrectionTask(id) }
        case .dismissCorrection:
            if let id = action.payload { dismissMissionCorrection(id) }
        case .openPlan:
            onOpenPlan?(task)
        case .runApprovedPlan:
            guard let plan = executableApprovedPlan else { return }
            runApprovedPlan(plan, mode: planCheckpointExecutionMode)
        case .runTask:
            onRunTask?(task)
        case .retry:
            onRetryTask?(task)
        case .checkTimedOutRun:
            guard let runID = action.payload.flatMap(UUID.init) else { return }
            taskQueue?.recheckTimedOutRun(runID, task: task, context: modelContext)
        case .resume:
            onResumeTask?(task)
        case .runRepair, .reviewProviderReservations:
            repairActionPresentation.start(action.kind, events: sortedEvents, runID: latestRun?.id, task: task) { onRetryTask?(task) }
        case .connectContainerCredential, .runWithoutContainerCredential:
            let answer: ContainerCredentialTrustService.Answer = action.kind == .connectContainerCredential ? .connect : .notNow
            let shown = TaskRunStopEvidence.containerCredentialQuestion(events: sortedEvents, runID: latestRun?.id)
            if ContainerCredentialTrustService.answer(answer, to: shown, task: task, modelContext: modelContext) { onRetryTask?(task) }
        case .reportProblem:
            reportCurrentFailure()
        case .openArtifact:
            guard let path = action.payload else { return }
            openGeneratedFile(path: path, destination: TaskGeneratedFiles.shelfDestination(for: path))
        case .closeTask, .closeAnyway, .closeWithoutRunningPlan, .reopenTask:
            toggleTaskDoneFromDecisionDock()
        case .switchRuntime:
            guard let runtime = action.payload else { return }
            TaskComposerCoordinator.requestDockRuntimeSwitch(to: runtime, task: task, cache: runtimeModelCache,
                prompt: sensitiveDataSwitchPrompt, blockedRunID: action.providerRetryRunID) {
                onRetryTask?(task)
            }
        }
    }

    private func prepareGitPublishProposal() {
        guard !isPreparingGitPublishProposal else { return }
        isPreparingGitPublishProposal = true
        gitPublishPreparationError = nil
        Task { @MainActor in
            defer { isPreparingGitPublishProposal = false }
            do {
                gitPublishProposal = try await TaskGitPullRequestPublishCoordinator(
                    modelContext: modelContext
                ).prepare(task: task)
                threadViewModel.refreshSnapshot(for: task)
            } catch {
                gitPublishPreparationError = error.localizedDescription
            }
        }
    }

    private func reportCurrentFailure() {
        guard let onReportProblem else { return }
        let run = latestRun
        let context = FeedbackTaskFailureSnapshotContextBuilder.make(run: run)
        onReportProblem(context.prefill, run?.id, context.runtimeEvidence, context.taskFailureOccurredAt)
    }

    private func approveSimilarRuntimePermissionForTask() {
        let action = TaskRuntimePermissionActionHandler.approveSimilarRuntimePermissionForTask(
            task,
            modelContext: modelContext,
            taskQueue: taskQueue,
            canApproveSimilarForTask: canApproveSimilarRuntimePermissionForTask
        )
        if action == .approveOnce {
            onApproveTask?(task)
        }
    }

    private var planCheckpointExecutionMode: TaskPlanExecutionMode {
        PlanCheckpointPolicy.executionMode(for: task, skipPermissions: taskSkipPermissions)
    }

    private var canToggleTaskDoneFromDecisionDock: Bool {
        task.status != .running && task.status != .draft
    }

    private func toggleTaskDoneFromDecisionDock() {
        if let onToggleDone {
            onToggleDone(task)
        } else {
            withAnimation(reduceMotion ? nil : .default) {
                task.isDone.toggle()
                task.updatedAt = Date()
                WorkspacePersistenceCoordinator.saveAndAutoExport(workspace: task.workspace, modelContext: modelContext)
            }
        }
    }

    private var composerFill: Color {
        isComposerFocused ? Stanford.composerSurfaceFocused : Stanford.composerSurface
    }

    private var composerStrokeColor: Color {
        if isDragOver || isComposerFocused {
            return Stanford.lagunita.opacity(Stanford.strokeFocus)
        }
        return Stanford.borderRest
    }

    private var composerStrokeWidth: CGFloat {
        isDragOver || isComposerFocused ? Stanford.strokeFocusWidth : 1
    }

    @ViewBuilder
    private var slashCommandMenuOverlay: some View {
        if showSlashMenu && !visibleSlashOptions.isEmpty {
            let opts = visibleSlashOptions
            VStack(spacing: 0) {
                ForEach(Array(opts.enumerated()), id: \.element.id) { index, opt in
                    let isSelected = index == min(composerDraft.slashSelectedIndex, opts.count - 1)
                    let meta = Self.slashOptionMeta(opt.id)
                    Button {
                        selectSlashOption(opt)
                    } label: {
                        HStack(spacing: 9) {
                            Image(systemName: meta.icon)
                                .font(Stanford.ui(SlashCommandMenuPresentation.iconSize, weight: .semibold))
                                .foregroundStyle(meta.color)
                                .frame(width: SlashCommandMenuPresentation.iconFrame)
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Text(opt.command.trimmingCharacters(in: .whitespaces))
                                        .font(Stanford.ui(SlashCommandMenuPresentation.commandFontSize, weight: .semibold, design: .monospaced))
                                    Text(meta.title)
                                        .font(Stanford.caption(SlashCommandMenuPresentation.titleFontSize))
                                        .foregroundStyle(Stanford.coolGrey)
                                        .lineLimit(1)
                                }
                                Text(meta.subtitle)
                                    .font(Stanford.caption(SlashCommandMenuPresentation.descriptionFontSize))
                                    .foregroundStyle(Stanford.coolGrey)
                                    .lineLimit(SlashCommandMenuPresentation.descriptionLineLimit)
                                    .truncationMode(.tail)
                                    .help(meta.subtitle)
                            }
                            Spacer()
                            if isSelected {
                                Image(systemName: "return")
                                    .font(Stanford.ui(SlashCommandMenuPresentation.returnIconSize))
                                    .foregroundStyle(.tertiary)
                            }
                        }
                        .padding(.horizontal, SlashCommandMenuPresentation.horizontalPadding)
                        .frame(height: SlashCommandMenuPresentation.rowHeight)
                        .background {
                            if isSelected {
                                RoundedRectangle(cornerRadius: SlashCommandMenuPresentation.rowCornerRadius, style: .continuous)
                                    .fill(Stanford.lagunita.opacity(SlashCommandMenuPresentation.selectedBackgroundOpacity))
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    if SlashCommandMenuPresentation.usesIconColumnDividers && index < opts.count - 1 {
                        SubtleDivider()
                            .padding(.leading, SlashCommandMenuPresentation.dividerLeadingPadding)
                            .padding(.trailing, SlashCommandMenuPresentation.dividerTrailingPadding)
                    }
                }
            }
            .padding(.vertical, SlashCommandMenuPresentation.menuVerticalPadding)
            .frame(maxWidth: SlashCommandMenuPresentation.maxWidth)
            .background(Stanford.cardBackground)
            .clipShape(RoundedRectangle(cornerRadius: SlashCommandMenuPresentation.menuCornerRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: SlashCommandMenuPresentation.menuCornerRadius, style: .continuous)
                    .stroke(Stanford.borderRest, lineWidth: 1)
            )
            .shadow(
                color: .black.opacity(SlashCommandMenuPresentation.shadowOpacity),
                radius: SlashCommandMenuPresentation.shadowRadius,
                y: SlashCommandMenuPresentation.shadowYOffset
            )
            .offset(y: -SlashCommandMenuPresentation.menuHeight(rowCount: visibleSlashOptions.count) - 8)
            .padding(.leading, 4)
        }
    }

    private func composerView(
        decisionDockPresentation: TaskDecisionDockPresentation?
    ) -> some View {
        let stop = capabilityAttention?.stop(of: task, runID: latestRun?.id, behind: decisionDockPresentation)
        let dock = stop == nil ? decisionDockPresentation : nil
        let composerShape = RoundedRectangle(cornerRadius: Stanford.radiusLarge, style: .continuous)
        // Read here, in `body`, and captured by the readers below: a change to
        // any of them re-runs this view, which hands the readers new values.
        let composerAttachments = attachedFiles
        let composerFocus = $isComposerFocused
        let placeholder = composerPlaceholder
        let taskIsRunning = task.status == .running
        let eligibilityPreviewRequest = runtimeEligibilityPreviewRequestBuilder()
        let toolbar = ComposerToolbar(
            model: task.model,
            reasoningEffort: task.reasoningEffort,
            runtimeID: task.runtimeID ?? AgentRuntimeID.claudeCode.rawValue,
            budget: task.tokenBudget,
            skills: task.skills,
            availableSkills: availableSkills,
            workspace: task.workspace,
            runtimeReadinessStates: runtimeReadinessStates,
            taskStatus: task.status,
            taskStatusOverride: composerTaskStatusOverride,
            showsTaskStatusPill: dock == nil && capabilityAttention?.stop(of: task, runID: latestRun?.id) == nil,
            isRunning: task.status == .running || isPlanning,
            // Set per keystroke by `composing(...)` in the reader below.
            hasInput: false,
            onAttachFile: { attachFile() },
            onPasteClipboard: { smartPaste() },
            onSend: { sendMessage() },
            onStop: (dock != nil || onCancelTask == nil) ? nil : { onCancelTask?(task) },
            onModelChange: { task.model = $0 },
            onReasoningEffortChange: { task.reasoningEffort = $0 },
            onRuntimeChange: { runtime, requestedModel in
                TaskComposerCoordinator.applyRuntimeSwitch(
                    to: runtime,
                    requestedModel: requestedModel,
                    task: task,
                    cache: runtimeModelCache,
                    source: "task_composer"
                )
            },
            sensitiveDataSwitchGuard: TaskComposerCoordinator.sensitiveDataSwitchGuard(for: task),
            onBudgetChange: { task.tokenBudget = $0 },
            onRemoveSkill: { skill in
                task.skills.removeAll { $0.id == skill.id }
                TaskCapabilitySnapshotter.capture(for: task)
                task.updatedAt = Date()
                AppLogger.breadcrumb(action: "task_skill_removed", category: "UI", taskID: task.id, fields: [
                    "source": "task_composer",
                    "skill_id": skill.id.uuidString,
                    "skill_name": skill.name,
                    "runtime": task.runtimeID ?? "none",
                    "workspace_id": task.workspace?.id.uuidString ?? "none"
                ])
            },
            onToggleSkill: { skill, enabled in
                if enabled {
                    if !task.skills.contains(where: { $0.id == skill.id }),
                       !AgentTask.storableSkills([skill], in: task.workspace).isEmpty {
                        task.skills.append(skill)
                    }
                } else {
                    task.skills.removeAll { $0.id == skill.id }
                }
                TaskCapabilitySnapshotter.capture(for: task)
                task.updatedAt = Date()
                let traceID = AuditTrace.make("task-skill-toggle")
                AppLogger.breadcrumb(action: enabled ? "task_skill_enabled" : "task_skill_disabled", category: "UI", taskID: task.id, traceID: traceID, fields: [
                    "source": "task_composer",
                    "skill_id": skill.id.uuidString,
                    "skill_name": skill.name,
                    "runtime": task.runtimeID ?? "none",
                    "workspace_id": task.workspace?.id.uuidString ?? "none"
                ])
                logTaskCapabilityContext(source: "task_skill_toggle", traceID: traceID, extraFields: [
                    "skill_id": skill.id.uuidString,
                    "skill_name": skill.name,
                    "skill_enabled": String(enabled)
                ])
            },
            onManageSkills: onManageSkills,
            skipPermissions: $taskSkipPermissions,
            policyLevelRaw: $taskPolicyLevelRaw,
            useAgentTeam: .constant(false),
            teamSize: .constant(3),
            isPlanMode: ComposerToolbar.goalModeBinding(for: task, selection: $isPlanMode),
            isPlanModeDisabled: TaskWorkspaceConsultationPolicy.isEnabled(for: task),
            planModeHelp: TaskWorkspaceConsultationPolicy.isEnabled(for: task)
                ? "Choose Work to use Goal Mode." : "Turn on Goal Mode to refine the task goal before resuming",
            onPolicyLevelChange: { level in
                TaskPolicyStore.recordSelection(
                    level: level,
                    task: task,
                    modelContext: modelContext,
                    source: "task_composer"
                )
                task.updatedAt = Date()
                WorkspacePersistenceCoordinator.saveAndAutoExport(workspace: task.workspace, modelContext: modelContext)
            },
            consultationMode: ComposerToolbar.workspaceConsultationBinding(
                for: task, in: modelContext, draft: composerDraft),
            consultationModeDisabled: task.status == .queued, consultationTask: task,
            showSecurityGate: true,
            sshConnections: sshConnections
        )

        return VStack(spacing: 0) {
            VStack(spacing: 0) {
                if let dock {
                    taskDecisionDock(dock)
                        .padding(.horizontal, TaskComposerPresentation.decisionDockHorizontalPadding)
                        .padding(.top, TaskComposerPresentation.decisionDockTopPadding)
                        .padding(.bottom, TaskComposerPresentation.decisionDockBottomPadding)

                    SubtleDivider()
                }
                if !attachedFiles.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(attachedFiles, id: \.self) { file in
                                fileChip(file)
                            }
                        }
                        .padding(.horizontal, 14)
                        .padding(.top, 10)
                        .padding(.bottom, 2)
                    }
                }

                // Everything that reads the typed text sits in a reader, so a
                // keystroke re-runs the field and the toolbar, not this view's
                // `body` and its transcript. See `TaskComposerDraft`.
                TaskComposerTextReader(draft: composerDraft) { text in
                    TextField(placeholder, text: Bindable(composerDraft).text, axis: .vertical)
                        .textFieldStyle(.plain)
                        .font(Stanford.chatBody())
                        .lineLimit(TaskComposerPresentation.inputLineLimit)
                        .padding(.horizontal, TaskComposerPresentation.inputHorizontalPadding)
                        .padding(.top, composerAttachments.isEmpty ? TaskComposerPresentation.inputTopPadding : TaskComposerPresentation.inputTopPaddingWithAttachments)
                        .padding(.bottom, TaskComposerPresentation.inputBottomPadding)
                        .focused(composerFocus)
                        .composerInput(focus: composerFocus) {
                            if showSlashMenu && !visibleSlashOptions.isEmpty {
                                selectSlashOption()
                            } else {
                                sendMessage()
                            }
                        }
                        .onKeyPress(.tab) {
                            if showSlashMenu && !visibleSlashOptions.isEmpty { selectSlashOption(); return .handled }
                            return .ignored
                        }
                        .onKeyPress(.upArrow) {
                            if showSlashMenu {
                                composerDraft.slashSelectedIndex = max(0, composerDraft.slashSelectedIndex - 1)
                                return .handled
                            }
                            return .ignored
                        }
                        .onKeyPress(.downArrow) {
                            if showSlashMenu {
                                composerDraft.slashSelectedIndex = min(visibleSlashOptions.count - 1, composerDraft.slashSelectedIndex + 1)
                                return .handled
                            }
                            return .ignored
                        }
                        // The probe was only ever armed from `ChatPanelView`, so
                        // typing into an open task — the composer this is — logged
                        // nothing at all. That silence is why the per-keystroke
                        // artifact walk went unmeasured for so long.
                        .onChange(of: text) {
                            composerDraft.noteTextChanged()
                            ComposerTypingStallProbe.shared.noteTyping()
                        }
                        .disabled(taskIsRunning)
                }

                ComposerSubmissionStatus(intent: composerDraft.submissionIntent)

                TaskComposerTextReader(draft: composerDraft) { text in
                    let previewRequest = eligibilityPreviewRequest(text)
                    toolbar.composing(
                        hasInput: TaskComposerCoordinator.hasInput(messageText: text, attachedFiles: composerAttachments),
                        previewState: composerDraft.eligibilityPreviewState,
                        previewSignature: previewRequest.signature
                    )
                    .runtimeEligibilityPreview(
                        previewRequest,
                        state: Bindable(composerDraft).eligibilityPreviewState,
                        submissionIntent: composerDraft.submissionIntent
                    ) { evaluatedRequest, allowed in
                        guard composerDraft.submissionIntent.consume(
                            evaluatedRequest: evaluatedRequest,
                            currentRequest: runtimeEligibilityPreviewRequest,
                            allowed: allowed
                        ) else { return }
                        sendMessage()
                    }
                }

            }
            .background(composerFill)
            .clipShape(composerShape)
            .overlay(
                composerShape
                    .stroke(composerStrokeColor, lineWidth: composerStrokeWidth)
            )
            .overlay(alignment: .topLeading) {
                TaskComposerTextReader(draft: composerDraft) { _ in
                    slashCommandMenuOverlay
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 11)
            .onDrop(of: [UTType.fileURL, UTType.image], isTargeted: $isDragOver) { providers in
                for provider in providers {
                    if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                        provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                            var fileURL: URL?
                            if let data = item as? Data {
                                fileURL = URL(dataRepresentation: data, relativeTo: nil)
                            } else if let url = item as? URL {
                                fileURL = url
                            }
                            guard let url = fileURL else { return }
                            DispatchQueue.main.async {
                                if !attachedFiles.contains(url.path) {
                                    attachedFiles.append(url.path)
                                }
                            }
                        }
                    } else if provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
                        provider.loadDataRepresentation(forTypeIdentifier: UTType.png.identifier) { data, _ in
                            guard let data else { return }
                            let tempPath = NSTemporaryDirectory() + "astra_drop_\(UUID().uuidString.prefix(8)).png"
                            try? data.write(to: URL(fileURLWithPath: tempPath))
                            DispatchQueue.main.async {
                                attachedFiles.append(tempPath)
                            }
                        }
                    }
                }
                return true
            }
        }
        .background { TaskComposerDraftKeeper(taskID: task.id, draft: composerDraft, files: $attachedFiles) }
        .taskChatContainerFrame(unobscuredWidth: taskChatUnobscuredWidth)
    }

    /// Smart paste: inspect clipboard and route to the right action.
    /// Returns true if it handled the paste (non-text content), false to
    /// let the TextField handle it natively (short text).
    @discardableResult
    private func smartPaste() -> Bool {
        let result = ComposerPasteIntake.intake(
            pasteboard: .general,
            existingAttachments: Set(attachedFiles)
        )
        attachedFiles.append(contentsOf: result.attachmentPaths)
        return result.handled
    }

    private func installPasteMonitor() {
        removePasteMonitor()
        pasteMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            if isComposerFocused,
               event.modifierFlags.contains(.command),
               event.charactersIgnoringModifiers == "v" {
                if smartPaste() { return nil }
            }
            return event
        }
    }

    private func removePasteMonitor() {
        if let monitor = pasteMonitor {
            NSEvent.removeMonitor(monitor)
            pasteMonitor = nil
        }
    }

    private func copiedTurn(_ run: TaskRunSnapshot) -> String {
        TaskConversationMarkdown.turn(
            for: run,
            in: currentThreadSnapshot,
            standaloneWithEarlierHistory: threadViewModel.hasEarlierHistory,
            standaloneWithNewerHistory: threadViewModel.hasNewerHistory
        )
    }

    private func pursueSuggestedNextStep(_ suggestion: String) {
        let trimmed = suggestion.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        composerDraft.text = trimmed
        isComposerFocused = true
    }

    // MARK: - Agentic Routine Creation

    private static let jsonBlockRegex = try? NSRegularExpression(
        pattern: "```json\\s*\\n([\\s\\S]*?)\\n\\s*```",
        options: []
    )

    /// Use the selected utility runtime to analyze the conversation context + user instruction and create a routine.
    /// Ask the selected utility runtime to summarize the task conversation so the user can resume later.
    /// Response is plain markdown (no JSON), inserted as a recap.result event.
    private func generateRecapAgentically() {
        // Utility-provider work counts as provider work: read-only forks
        // block it the same way as conversation continuations.
        if let readOnlyReason = TaskForkPolicyService.readOnlyReason(for: task) {
            recordForkReadOnlyBlock(readOnlyReason)
            return
        }
        let conversationSnapshot = scheduleConversationContext
        guard !conversationSnapshot.isEmpty else {
            recapStatusMessage = "Nothing to recap yet — this task has no conversation."
            return
        }

        isGeneratingRecap = true
        recapStatusMessage = nil

        let workspacePath = task.workspace?.primaryPath ?? ""

        let systemPrompt = """
        The user typed /recap. They are the sole reader and will use this to resume their own work on this task after a context switch.

        Read the conversation above and produce a recap in this exact format. OMIT any section that would be empty — don't write "(none)" or placeholders.

        ## Intent
        One sentence describing the current exploration, candidate goal, or what "done" looks like if a goal exists.

        ## Progress
        - Bullets: what was done, plus the non-obvious *why* behind any decision (decisions rot fastest from memory).
        - Max 5 bullets.

        ## Next steps
        - Ordered bullets of concrete actions. The first one must be immediately executable without further thinking.
        - Max 5 bullets.

        ## Watch out
        - Gotchas, blockers, dead-ends already ruled out, things waiting on someone else.
        - Skip this section entirely if there's nothing meaningful to flag.

        Rules:
        - Target ≤150 words total, hard cap 250.
        - Markdown only. No preamble, no sign-off, no meta commentary like "Here is your recap".
        - If the conversation has fewer than ~3 substantive exchanges, reply with a single sentence saying there isn't enough yet to recap.

        Current task title: \(task.title)
        Current task goal: \(task.goal)
        """

        let messages: [(role: String, content: String)] = [
            (role: "user", content: """
            Here is the conversation so far on this task:

            \(String(conversationSnapshot.prefix(12000)))
            """)
        ]
        let roleRuntime = utilityRuntime(for: .summarizer)
        TaskRoleProfileStore.recordSelected(roleRuntime.selection, task: task, modelContext: modelContext)

        Task {
            let result = await SpecEngine.chat(
                messages: messages,
                workspacePath: workspacePath,
                skillContext: systemPrompt,
                utilityRuntime: roleRuntime.configuration
            )

            await MainActor.run {
                guard !WorkspaceArchiveGate.dropsAnswer(for: task) else { return isGeneratingRecap = false }
                switch result {
                case .success(let response):
                    let trimmed = response.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else {
                        isGeneratingRecap = false
                        recapStatusMessage = "Recap came back empty. Try again."
                        return
                    }
                    let event = TaskEvent(task: task, eventType: TaskEventTypes.System.recapResult, payload: trimmed)
                    modelContext.insert(event)
                    // Stamp the task and save so views that read its history
                    // refresh immediately — otherwise the bubble can lag behind
                    // the spinner by several seconds.
                    task.updatedAt = Date()
                    WorkspacePersistenceCoordinator.saveAndAutoExport(workspace: task.workspace, modelContext: modelContext)
                    isGeneratingRecap = false
                case .failure(let error):
                    isGeneratingRecap = false
                    recapStatusMessage = "Failed to generate recap: \(error.localizedDescription)"
                }
            }
        }
    }

    private func createScheduleAgentically(instruction: String) {
        if let readOnlyReason = TaskForkPolicyService.readOnlyReason(for: task) {
            recordForkReadOnlyBlock(readOnlyReason)
            return
        }
        guard let ws = task.workspace else {
            setScheduleStatusMessage("No workspace found for this task.")
            return
        }

        let conversationSnapshot = scheduleConversationContext
        let source = ScheduleSourceContext(
            taskID: task.id,
            title: task.title,
            goal: task.goal,
            runtimeID: task.resolvedRuntimeID.rawValue,
            model: task.model,
            reasoningEffort: task.reasoningEffort,
            tokenBudget: task.tokenBudget,
            conversationContext: conversationSnapshot
        )

        scheduleCreationTaskID = source.taskID
        clearScheduleStatusMessage(for: source.taskID)

        let existingSchedules = ws.schedules.map { "\($0.name) (\($0.frequencySummary))" }.joined(separator: ", ")
        let skillList = availableSkills.map { $0.name }.joined(separator: ", ")
        let workspacePath = ws.primaryPath

        let systemPrompt = """
        You are a routines assistant. The user is working on an existing task and wants to create a routine from it.

        Analyze the user's instruction and the conversation context to create a routine. You must output a single JSON block with the routine configuration.

        ## Rules
        - Infer the schedule type (once, interval, daily, weekly) from the instruction
        - Write detailed, self-contained instructions that capture the full intent from both the instruction AND the conversation context
        - The instructions should be specific enough that an agent running this routine later (with no other context) can execute it correctly
        - Pick a short, descriptive name for the routine
        - Add a short description if it helps distinguish the routine in a list
        - Include routinePaths only if the instruction explicitly names local folders
        - If the instruction mentions a time, use it. Otherwise pick a sensible default (9:00 for daily, Monday 9:00 for weekly)
        - For interval: common values are 900 (15m), 1800 (30m), 3600 (1h), 14400 (4h), 43200 (12h)
        - For daily/weekly: hour is 0-23, minute is 0/15/30/45
        - For weekly: dayOfWeek 1=Sunday, 2=Monday, 3=Tuesday, 4=Wednesday, 5=Thursday, 6=Friday, 7=Saturday

        Existing routines: \(existingSchedules.isEmpty ? "none" : existingSchedules)
        Available capabilities to attach: \(skillList.isEmpty ? "none" : skillList)

        Current task title: \(source.title)
        Current task goal: \(source.goal)

        Output ONLY a JSON block — no other text:
        ```json
        {"name": "...", "description": "...", "instructions": "detailed instructions", "scheduleType": "daily|weekly|interval|once", "intervalSeconds": 3600, "dailyHour": 9, "dailyMinute": 0, "weeklyDayOfWeek": 2, "routinePaths": ["/absolute/folder"], "skills": ["skill name", ...], "model": "\(source.model)"}
        ```
        Only include fields relevant to the chosen scheduleType. skills and routinePaths are optional.
        """

        let messages: [(role: String, content: String)] = [
            (role: "user", content: """
            Here is the conversation context from the current task:

            \(conversationSnapshot.isEmpty ? "(no conversation yet)" : String(conversationSnapshot.prefix(8000)))

            ---

            Create a routine: \(instruction)
            """)
        ]
        let roleRuntime = utilityRuntime(for: .summarizer)
        TaskRoleProfileStore.recordSelected(roleRuntime.selection, task: task, modelContext: modelContext)

        Task {
            let result = await SpecEngine.chat(
                messages: messages,
                workspacePath: workspacePath,
                skillContext: systemPrompt,
                utilityRuntime: roleRuntime.configuration
            )

            await MainActor.run {
                if scheduleCreationTaskID == source.taskID {
                    scheduleCreationTaskID = nil
                }
                guard !WorkspaceArchiveGate.dropsAnswer(for: task) else { return }

                switch result {
                case .success(let response):
                    parseAndCreateSchedule(from: response, workspace: ws, source: source)
                case .failure(let error):
                    setScheduleStatusMessage("Failed to create routine: \(error.localizedDescription)", for: source.taskID)
                }
            }
        }
    }

    /// Parse the provider's JSON response and create the routine schedule.
    private func parseAndCreateSchedule(from response: String, workspace: Workspace, source: ScheduleSourceContext) {
        guard let regex = Self.jsonBlockRegex,
              let match = regex.firstMatch(in: response, range: NSRange(response.startIndex..., in: response)),
              let jsonRange = Range(match.range(at: 1), in: response) else {
            // Try parsing the whole response as JSON (providers sometimes skip the fences)
            if let data = response.trimmingCharacters(in: .whitespacesAndNewlines).data(using: .utf8),
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                createScheduleFromJSON(json, workspace: workspace, source: source)
                return
            }
            setScheduleStatusMessage(
                "Could not parse routine configuration. Try again with clearer instructions.",
                for: source.taskID
            )
            return
        }

        let jsonStr = String(response[jsonRange])
        guard let data = jsonStr.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            setScheduleStatusMessage("Invalid routine configuration. Try again.", for: source.taskID)
            return
        }

        createScheduleFromJSON(json, workspace: workspace, source: source)
    }

    /// Create a routine from parsed JSON fields.
    private func createScheduleFromJSON(_ json: [String: Any], workspace: Workspace, source: ScheduleSourceContext) {
        let name = json["name"] as? String ?? source.title
        let goal = (json["instructions"] as? String) ?? (json["goal"] as? String) ?? source.goal
        let description = json["description"] as? String ?? ""
        let scheduleTypeRaw = json["scheduleType"] as? String ?? "daily"
        let scheduleType = ScheduleType(rawValue: scheduleTypeRaw) ?? .daily

        let schedule = TaskSchedule(name: name, goal: goal, workspace: workspace, scheduleType: scheduleType)
        schedule.routineDescription = description

        if let interval = json["intervalSeconds"] as? Int { schedule.intervalSeconds = interval }
        if let hour = json["dailyHour"] as? Int { schedule.dailyHour = hour }
        if let minute = json["dailyMinute"] as? Int { schedule.dailyMinute = minute }
        if let dow = json["weeklyDayOfWeek"] as? Int { schedule.weeklyDayOfWeek = dow }
        if let paths = json["routinePaths"] as? [String] { schedule.routinePaths = paths }
        schedule.runtimeID = source.runtimeID
        if let m = json["model"] as? String { schedule.model = m } else { schedule.model = source.model }
        // Only carried when the routine kept the task's model: an effort label
        // is per-model, so a JSON override drops it rather than mismatching.
        schedule.reasoningEffort = schedule.model == source.model ? source.reasoningEffort : nil
        schedule.tokenBudget = source.tokenBudget
        schedule.conversationContext = source.conversationContext
        schedule.sourceTaskID = source.taskID

        // Compute initial nextFireDate
        let now = Date()
        switch scheduleType {
        case .once:
            schedule.nextFireDate = now.addingTimeInterval(60)
        case .interval:
            schedule.nextFireDate = now.addingTimeInterval(TimeInterval(schedule.intervalSeconds))
        case .daily:
            schedule.nextFireDate = Calendar.current.nextDate(
                after: now,
                matching: DateComponents(hour: schedule.dailyHour, minute: schedule.dailyMinute),
                matchingPolicy: .nextTime
            ) ?? now.addingTimeInterval(86400)
        case .weekly:
            schedule.nextFireDate = Calendar.current.nextDate(
                after: now,
                matching: DateComponents(hour: schedule.dailyHour, minute: schedule.dailyMinute, weekday: schedule.weeklyDayOfWeek),
                matchingPolicy: .nextTime
            ) ?? now.addingTimeInterval(604800)
        }

        // Attach skills by name
        if let skillNames = json["skills"] as? [String] {
            let globalSkills = (try? modelContext.fetch(FetchDescriptor<Skill>(predicate: #Predicate { $0.isGlobal == true }))) ?? []
            let matchedIDs = WorkspaceCapabilities.routineSkills(in: workspace, globalSkills: globalSkills)
                .filter { skillNames.contains($0.name) }.map { $0.id.uuidString }
            schedule.skillIDs = matchedIDs
        }

        modelContext.insert(schedule)
        WorkspacePersistenceCoordinator.saveAndAutoExport(workspace: workspace, modelContext: modelContext)

        setScheduleStatusMessage("Routine **\(name)** created — \(schedule.frequencySummary)", for: source.taskID)

        AppLogger.audit(.taskStats, category: "UI", fields: [
            "event": "schedule_created",
            "source": "agentic_slash_command",
            "source_task_id": source.taskID.uuidString,
            "workspace_id": workspace.id.uuidString,
            "schedule_type": scheduleTypeRaw
        ])
    }

    // MARK: - Helpers

    private func runApprovedPlan(_ plan: TaskPlanPayload, mode: TaskPlanExecutionMode) {
        guard let taskQueue,
              TaskApprovedPlanRunCommand.isEnabled(for: task, hasQueue: true) else { return }

        guard case .success(let submission)? = TaskApprovedPlanRunCommand.submit(
            plan: plan,
            mode: mode,
            task: task,
            modelContext: modelContext,
            hasQueue: true,
            recordReadOnlyBlock: recordForkReadOnlyBlock,
            recordAdditionalPolicy: {
                recordCurrentTaskPolicyIfNeeded(source: "approved_plan_run")
            }
        ) else { return }
        showPlanCanvasIfNeeded()
        threadViewModel.refreshSnapshot(for: task)

        taskQueue.signalExecutionRequest(
            id: submission.requestID,
            task: task,
            modelContext: modelContext
        )
    }

    private func showPlanCanvasIfNeeded() {
        guard !isPlanCanvasVisible else { return }
        onOpenPlan?(task)
    }

    private func cancelComposerSubmission() {
        composerDraft.submissionIntent.cancel()
    }

    private func sendMessage() {
        let sendAction = TaskComposerCoordinator.sendAction(
            messageText: composerDraft.text,
            attachedFiles: attachedFiles,
            hasWorkspace: task.workspace != nil
        )
        guard sendAction != .none else { return }
        if let readOnlyReason = TaskForkPolicyService.readOnlyReason(for: task),
           sendAction.launchesProviderWork {
            recordForkReadOnlyBlock(readOnlyReason)
            return
        }
        if sendAction.launchesProviderWork,
           !composerDraft.submissionIntent.canSubmitOrWait(
                request: runtimeEligibilityPreviewRequest,
                state: composerDraft.eligibilityPreviewState,
                canExecute: selectedComposerRuntimeCanExecuteRequest
           ) { return }
        shouldScrollAfterUserMessage = true

        resumeLatestHistory()
        switch sendAction {
        case .none:
            return
        case .remember(let memoryText):
            if !memoryText.isEmpty {
                task.workspace?.memories.append(memoryText)
                let confirmEvent = TaskEvent(task: task, eventType: TaskEventTypes.System.info, payload: "💾 Memory saved: \"\(memoryText)\"")
                modelContext.insert(confirmEvent)
            }
            composerDraft.text = ""
            return
        case .recap:
            composerDraft.text = ""
            generateRecapAgentically()
            return
        case .routine(let instructions):
            composerDraft.text = ""
            if let instructions {
                createScheduleAgentically(instruction: instructions)
            } else {
                showScheduleEditor = true
            }
            return
        case .mcpInstall(let request):
            recordMCPInstallCommand(composerDraft.text, assistantMessage: "I found an MCP install target. Review it before ASTRA saves or enables anything.")
            onStartMCPInstallReview?(request)
            return
        case .mcpInstallFailure(let message):
            recordMCPInstallCommand(composerDraft.text, assistantMessage: message)
            return
        case .message:
            // Recomposed once the send is certain, naming durable copies of pastes and image drops.
            let attachments = TaskInputMaterializer.durableAttachmentPaths(attachedFiles, for: task)
            sendConversationMessage(TaskComposerCoordinator.composedMessage(messageText: composerDraft.text, attachedFiles: attachments), attachmentPaths: attachments)
        }
    }

    private func recordMCPInstallCommand(_ input: String, assistantMessage: String) {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        composerDraft.text = ""
        if !trimmed.isEmpty {
            TaskEventInsertionService.insert(TaskEvent(
                task: task,
                eventType: TaskEventTypes.Conversation.userMessage,
                payload: trimmed
            ), into: modelContext)
        }
        modelContext.insert(TaskEvent(
            task: task,
            eventType: TaskEventTypes.System.info,
            payload: assistantMessage
        ))
        task.updatedAt = Date()
        WorkspacePersistenceCoordinator.saveAndAutoExport(workspace: task.workspace, modelContext: modelContext)
        threadViewModel.refreshSnapshot(for: task)
    }

    private var selectedComposerRuntimeCanExecuteRequest: Bool {
        let runtime = task.resolvedRuntimeID
        return RuntimeEligibilitySubmissionPolicy.canExecute(
            hasInput: hasInput,
            runtime: runtime,
            readinessStates: runtimeReadinessStates,
            previewState: composerDraft.eligibilityPreviewState,
            signature: runtimeEligibilityPreviewRequest.signature
        )
    }

    /// Mirrors `TaskQueue.recordForkReadOnlyBlock`: repeated sends while the
    /// fork stays read-only must not append duplicate system notes.
    private func recordForkReadOnlyBlock(_ reason: String) {
        guard !task.events.contains(where: {
            $0.type == TaskEventTypes.System.info.rawValue && $0.payload == reason
        }) else { return }
        modelContext.insert(TaskEvent(
            task: task,
            eventType: TaskEventTypes.System.info,
            payload: reason
        ))
        WorkspacePersistenceCoordinator.saveAndAutoExport(workspace: task.workspace, modelContext: modelContext)
        threadViewModel.refreshSnapshot(for: task)
    }

    private func sendConversationMessage(_ msg: String, attachmentPaths: [String]) {
        if let readOnlyReason = TaskForkPolicyService.readOnlyReason(for: task) {
            recordForkReadOnlyBlock(readOnlyReason)
            return
        }
        // Attachment paths are embedded in `msg` and recorded beside it, but the
        // composer state must outlive a failed durable submission: clear alongside
        // `composerDraft.text` in each success branch, never up front, so a retry
        // from the retained composer rebuilds the message with its files.
        let usesGoalMode = TaskWorkspaceConsultationPolicy.goalModeSelection(for: task, localSelection: isPlanMode)
        let traceID = AuditTrace.make(usesGoalMode ? "task-plan-chat" : "task-chat")
        AppLogger.breadcrumb(action: usesGoalMode ? "task_plan_chat_sent" : "task_chat_sent", category: "UI", taskID: task.id, traceID: traceID, fields: [
            "source": usesGoalMode ? "task_plan_chat" : "task_continue_chat",
            "runtime": task.runtimeID ?? "none",
            "model": task.model,
            "workspace_id": task.workspace?.id.uuidString ?? "none",
            "task_status": task.status.rawValue,
            "message_length": String(msg.count)
        ])
        if usesGoalMode {
            guard sendPlanningMessage(msg, attachmentPaths: attachmentPaths, traceID: traceID) else { return }
            (composerDraft.text, attachedFiles) = ("", [])
            return
        }
        if task.status == .queued {
            guard let taskQueue, taskQueue.moveQueuedTaskToDraftForEditing(task, modelContext: modelContext) else {
                AppLogger.audit(.taskFailed, category: "UI", taskID: task.id, fields: ["operation": "move_queued_task_to_draft", "result": "rejected_or_persist_failed"], level: .error)
                return
            }
            composerDraft.text = ""
            attachedFiles = []
            let systemEvent = TaskEvent(task: task, eventType: TaskEventTypes.Task.started, payload: "Moved back to draft for editing.")
            modelContext.insert(systemEvent)
            let userEvent = TaskEvent(task: task, eventType: TaskEventTypes.Conversation.userMessage, payload: msg)
            TaskEventInsertionService.insert(userEvent, attachmentPaths: attachmentPaths, into: modelContext)
            AppLogger.audit(.taskRetried, category: "UI", taskID: task.id, fields: [
                "status": "draft",
                "source": "chat_message"
            ])
            onMoveToDraft?(task)
        } else if [.running, .pendingUser, .completed, .failed, .budgetExceeded, .cancelled].contains(task.status), let taskQueue {
            let continuation = TaskConversationContinuationService.continueConversation(
                message: msg,
                attachmentPaths: attachmentPaths,
                task: task,
                policyLevel: currentTaskPolicyLevel,
                source: "task_continue_chat",
                traceID: traceID,
                taskQueue: taskQueue,
                modelContext: modelContext
            )
            guard case .success = continuation else { return }
            composerDraft.text = ""
            attachedFiles = []
        } else {
            let event = TaskEvent(task: task, eventType: TaskEventTypes.Conversation.userMessage, payload: msg)
            TaskEventInsertionService.insert(event, attachmentPaths: attachmentPaths, into: modelContext)
            composerDraft.text = ""
            attachedFiles = []
        }
    }

    private func sendPlanningMessage(_ msg: String, attachmentPaths: [String], traceID: String = AuditTrace.make("task-plan-chat")) -> Bool {
        TaskWorkspaceConsultationPolicy.acceptPlanningSubmission(for: task) {
            guard !isPlanning else { return false }
            if let readOnlyReason = TaskForkPolicyService.readOnlyReason(for: task) {
                recordForkReadOnlyBlock(readOnlyReason)
                return false
            }

            shouldScrollAfterUserMessage = true
            resumeLatestHistory()
            let userEvent = TaskEvent(task: task, type: TaskPlanConversationEventTypes.userMessage, payload: msg)
            TaskEventInsertionService.insert(userEvent, attachmentPaths: attachmentPaths, into: modelContext)
            task.updatedAt = Date()
            WorkspacePersistenceCoordinator.saveAndAutoExport(workspace: task.workspace, modelContext: modelContext)
            threadViewModel.refreshSnapshot(for: task)

            let history = planningConversationHistory(appendingUserMessage: msg)
            let workspacePath = planningWorkspacePath
            let skillContext = planModeSkillContext()
            isPlanning = true
            logTaskCapabilityContext(source: "task_plan_chat", traceID: traceID)
            let roleRuntime = utilityRuntime(for: .planner)
            TaskRoleProfileStore.recordSelected(roleRuntime.selection, task: task, modelContext: modelContext)

            Task {
                let result = await SpecEngine.chat(
                    messages: history,
                    workspacePath: workspacePath,
                    skillContext: skillContext,
                    utilityRuntime: roleRuntime.configuration
                )

                await MainActor.run {
                    isPlanning = false
                    guard !WorkspaceArchiveGate.dropsAnswer(for: task) else { return }
                    switch result {
                    case .success(let response):
                        let assistantEvent = TaskEvent(
                            task: task,
                            type: TaskPlanConversationEventTypes.assistantMessage,
                            payload: TaskPlanService.userVisiblePlanningText(from: response)
                        )
                        modelContext.insert(assistantEvent)

                        let existingPlan = TaskPlanService.reconstruct(for: task).plan
                        var plan = TaskPlanService.parsePlanPayload(from: response)
                            ?? TaskPlanFallbackBuilder.plan(from: response, fallbackGoal: msg)
                        if let existingPlan {
                            plan.planID = existingPlan.planID
                            TaskPlanService.recordUpdated(plan, task: task, modelContext: modelContext)
                        } else {
                            TaskPlanService.recordCreated(plan, task: task, modelContext: modelContext)
                        }

                    case .failure(let error):
                        let errorEvent = TaskEvent(
                            task: task,
                            type: TaskPlanConversationEventTypes.assistantMessage,
                            payload: "Goal mode failed: \(error.localizedDescription)"
                        )
                        modelContext.insert(errorEvent)
                    }

                    task.updatedAt = Date()
                    WorkspacePersistenceCoordinator.saveAndAutoExport(workspace: task.workspace, modelContext: modelContext)
                    threadViewModel.refreshSnapshot(for: task)
                }
            }
            return true
        }
    }

    private var planningWorkspacePath: String {
        if !TaskWorkspaceAccess(task: task).codeWorkingDirectory.isEmpty {
            return TaskWorkspaceAccess(task: task).codeWorkingDirectory
        }
        return task.workspace?.primaryPath ?? FileManager.default.currentDirectoryPath
    }

    private func initializeTaskPolicySelection() {
        let level = TaskPolicyStore.latestSelectedLevel(for: task)
            ?? AgentPolicyDefaults.effectiveLevel(
                workspace: task.workspace,
                globalDefaultRaw: defaultAgentPolicyLevelRaw,
                skipPermissions: globalSkipPermissions
            )
        taskPolicyLevelRaw = level.rawValue
        taskSkipPermissions = level == .autonomous
    }

    private var currentTaskPolicyLevel: AgentPolicyLevel {
        taskSkipPermissions ? AgentPolicyLevel.autonomous : AgentPolicyLevel.normalized(taskPolicyLevelRaw)
    }

    private func recordCurrentTaskPolicyIfNeeded(source: String) {
        TaskConversationContinuationService.recordPolicyLevelIfChanged(
            currentTaskPolicyLevel,
            task: task,
            source: source,
            modelContext: modelContext
        )
    }

    private func planningConversationHistory(appendingUserMessage _: String) -> [(role: String, content: String)] {
        if let exactContext = exactRecentTaskConversationContext(includePlanningAndSystem: false) {
            var messages: [(role: String, content: String)] = [
                (role: "user", content: exactContext)
            ]
            messages.append(contentsOf: currentThreadSnapshot.conversationItems.compactMap { item in
                switch item {
                case .planUserMessage(let text, _):
                    return (role: "user", content: text)
                case .planAssistantMessage(let text, _):
                    return (role: "assistant", content: text)
                case .userMessage, .agentResponse, .scheduleResult, .systemInfo, .systemNotes, .recapResult, .externalAction, .agentCommands, .systemError:
                    return nil
                }
            })
            return messages
        }

        let recentSnapshotItems = currentThreadSnapshot.conversationItems.dropFirst().suffix(24)
        var messages: [(role: String, content: String)] = [
            (role: "user", content: "Current task goal:\n\(task.goal)")
        ]
        messages.append(contentsOf: recentSnapshotItems.compactMap { item in
            switch item {
            case .userMessage(_, let text, _), .planUserMessage(let text, _):
                return (role: "user", content: text)
            case .planAssistantMessage(let text, _):
                return (role: "assistant", content: text)
            case .agentResponse(let run):
                let response = run.output.isEmpty
                    ? currentThreadSnapshot.protocolState(for: run).completionSummary
                    : run.output
                return response.map { (role: "assistant", content: String($0.prefix(2000))) }
            case .scheduleResult, .systemInfo, .systemNotes, .recapResult, .externalAction, .agentCommands, .systemError:
                return nil
            }
        })
        return messages
    }

    private func planModeSkillContext() -> String {
        var context = """
        GOAL MODE:
        You are helping the user refine or revise the approved goal and plan for an existing ASTRA task. Do not execute tools, shell commands, writes, or external mutations. Use the visible conversation context to propose a safe execution plan.
        The user confirms the plan through ASTRA's Plan controls. The confirmation button is named "Approve Plan"; do not tell them to click "Create Task" in Goal Mode.

        Return concise planning prose, then include exactly one structured plan line using this prefix:
        ASTRA_PLAN {"version":1,"planID":"UUID","title":"Short title","goal":"Brief goal summary","steps":[{"id":"stable-step-id","title":"Step title","detail":"What to do","status":"pending","risk":"low","likelyTools":["Read"],"doneSignal":"How ASTRA knows this step is done","outputs":[{"kind":"file","scope":"task_output","path":"relative/path.ext","required":true,"prepareParentDirectories":true}]}],"validationContract":{"version":1,"assertions":[{"id":"artifact-exists","scope":"plan","description":"Generated artifact exists","method":"artifact","required":true,"path":"relative/path.ext"},{"id":"artifact-text","scope":"plan","description":"Generated artifact contains expected text","method":"text_contains","required":true,"path":"relative/path.ext","evidenceQuery":"Expected visible text"}]}}

        Step risk must be low, medium, or high. Step status must be pending. Include every likely permission needed for each step: Read for inspection, Grep for search, Write for creating files, Edit for changing existing files, and Bash for tests/builds/scripts. If a step creates an HTML/CSS/JS/file artifact, include Write in likelyTools and add an outputs entry with kind file, scope task_output, and the relative path. Use task_output for generated task artifacts; use workspace only when the user explicitly asks to modify the project/repository. Include a done signal for each step. Include validationContract assertions when the task has verifiable proof, such as commands that must exit 0, artifacts that must exist, file text that must be present, manual approvals, structured text evidence, browser-visible behavior in a generated artifact, or independent verifier review. Use method values command, artifact, text_contains, manual, text_evidence, browser_behavior, or verifier. For generated files, prefer artifact plus text_contains assertions instead of shell commands; set path to the generated artifact path and evidenceQuery to the expected text. For browser_behavior, set path to the generated HTML/artifact path and evidenceQuery to the expected visible text. Command assertions must be a single allowlisted command and must not use shell composition such as &&, ||, semicolons, pipes, or redirects. Use scope plan for final proof and scope step with stepID for step-specific proof. The user must confirm from the Plan panel before execution starts.
        """

        let capabilityContext = taskCapabilitySkillContext()
        if !capabilityContext.isEmpty {
            context += "\n\n" + capabilityContext
        }
        return context
    }

    private func taskCapabilitySkillContext() -> String {
        let resolver = TaskCapabilityResolver(task: task)
        let scope = resolver.promptScope()
        let skills = scope.behaviorSkills
        let connectors = scope.connectors
        let localTools = scope.localTools

        var sections: [String] = []
        if !skills.isEmpty {
            sections.append(skills.map { skill in
                var desc = "## Skill: \(skill.name)\nInstructions:\n\(skill.behaviorInstructions)"
                if !skill.connectors.isEmpty {
                    desc += "\nConnectors: \(skill.connectorSummary)"
                }
                if !skill.localTools.isEmpty {
                    desc += "\nLocal Tools: \(skill.localToolSummary)"
                }
                if !skill.environmentKeys.isEmpty {
                    desc += "\nEnvironment Variables: \(skill.environmentKeys.joined(separator: ", "))"
                }
                if !skill.customTools.isEmpty {
                    desc += "\nCustom Tools: \(skill.customTools.joined(separator: ", "))"
                }
                return desc
            }.joined(separator: "\n\n"))
        }
        if !connectors.isEmpty {
            let connectorList = connectors.map { "- \($0.name) (\($0.serviceType))" }.joined(separator: "\n")
            sections.append("Enabled connectors for this task:\n\(connectorList)")
        }
        if !localTools.isEmpty {
            let toolList = localTools.map { "- \($0.name) (\($0.toolType))" }.joined(separator: "\n")
            sections.append("Enabled local tools for this task:\n\(toolList)")
        }
        if scope.prunedForBrowserTask, !scope.excludedSkillNames.isEmpty {
            sections.append("Configured capabilities excluded from this provider task scope:\n\(scope.excludedSkillNames.map { "- \($0)" }.joined(separator: "\n"))")
        }
        return sections.joined(separator: "\n\n")
    }

    private static let imageExtensions: Set<String> = ["png", "jpg", "jpeg", "gif", "webp", "tiff", "bmp", "heic"]

    private func fileChip(_ file: String) -> some View {
        let ext = URL(fileURLWithPath: file).pathExtension.lowercased()
        let isImage = Self.imageExtensions.contains(ext)

        return HStack(spacing: 6) {
            if isImage, let nsImage = NSImage(contentsOfFile: file) {
                Image(nsImage: nsImage)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(width: 22, height: 22)
                    .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
            } else {
                Image(systemName: Formatters.fileIcon(for: file))
                    .font(Stanford.ui(11))
                    .foregroundStyle(Stanford.lagunita)
                    .frame(width: 16)
            }
            Text(URL(fileURLWithPath: file).lastPathComponent)
                .font(Stanford.caption(12))
                .foregroundStyle(Stanford.black)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: 180)
            Button {
                attachedFiles.removeAll { $0 == file }
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(Stanford.ui(11))
                    .foregroundStyle(Stanford.coolGrey.opacity(0.72))
            }
            .buttonStyle(.plain)
            .help("Remove attachment")
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 4)
        .background(Color.primary.opacity(0.035))
        .clipShape(RoundedRectangle(cornerRadius: Stanford.radiusMedium, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Stanford.radiusMedium, style: .continuous)
                .stroke(Stanford.borderRest, lineWidth: 1)
        )
    }

    private func attachFile() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = true
        panel.message = "Select files or images to attach"
        if panel.runModal() == .OK {
            for url in panel.urls {
                if !attachedFiles.contains(url.path) {
                    attachedFiles.append(url.path)
                }
            }
        }
    }


    private func formatDuration(_ seconds: Int) -> String {
        if seconds < 60 { return "\(seconds)s" }
        return "\(seconds / 60)m \(seconds % 60)s"
    }

    private func formatChatDuration(_ seconds: Int) -> String {
        let clamped = max(0, seconds)
        if clamped < 60 {
            return "\(clamped) sec"
        }

        let totalMinutes = clamped / 60
        let remainingSeconds = clamped % 60
        if totalMinutes < 60 {
            if remainingSeconds == 0 {
                return "\(totalMinutes) min"
            }
            return "\(totalMinutes) min, \(remainingSeconds) sec"
        }

        let hours = totalMinutes / 60
        let remainingMinutes = totalMinutes % 60
        if remainingMinutes == 0 {
            return "\(hours) hr"
        }
        return "\(hours) hr, \(remainingMinutes) min"
    }

}
