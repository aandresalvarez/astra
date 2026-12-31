import SwiftUI
import SwiftData
import ASTRACore
import ASTRAModels
import ASTRAPersistence

/// Chat message for the conversation
struct ChatMessage: Identifiable {
    let id = UUID()
    let role: String  // "user" or "assistant"
    let content: String
    let timestamp = Date()
}

struct DraftChatMessagePayload: Codable {
    let role: String
    let content: String
}

/// Shown when no task is selected — conversational task creation
struct ChatPanelView: View {
    private static let jsonBlockRegex = try? NSRegularExpression(pattern: "```json\\s*\\n([\\s\\S]*?)\\n\\s*```")
    static let newTaskPrompts = [
        "What should we get done?",
        "Where should we start?",
        "What’s the next move?",
        "What problem are we solving?",
        "What should we prototype?",
        "What’s worth solving next?",
        "What idea should we test?",
        "What should we make real?",
        "Start with a question, goal, or problem.",
    ]

    var taskQueue: TaskQueue?
    var workspace: Workspace?
    var sshReloadTrigger: Int = 0
    var draftToLoad: AgentTask?
    var onQuickRun: ((AgentTask) -> Void)?
    var onTaskCreated: ((AgentTask) -> Void)?
    var onAddSSHConnection: (() -> Void)?
    var onManageSkills: (() -> Void)?
    var isPlanCanvasVisible = false
    var onOpenPlan: ((AgentTask) -> Void)?
    var onStartWorkspaceAppStudio: ((String?) -> Void)?
    var onStartMCPInstallReview: ((MCPInstallChatRequest) -> Void)?
    var idleLayout = ChatPanelIdleLayout.hero
    /// Each increase puts the caret in the composer.
    var composerFocusRequest = 0
    var onConversationChange: ((Bool) -> Void)?
    var unsentDraft: WorkspaceComposerDraftSlot?

    @Environment(\.modelContext) var modelContext
    @Environment(\.newTaskWorkspaceSwitcher) private var workspaceSwitcher
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State var messageText = ""
    @State var messages: [ChatMessage] = []
    @State private var isChatAtBottom = true
    @State private var hasUnseenChatActivity = false
    @State var isThinking = false
    @State private var extractedSpec: TaskSpec?
    @State private var showSpecCard = false
    // Read by `runtimeEligibilityPreviewRequest` in RuntimeEligibilityPreviewModifier.swift.
    @State var attachedFiles: [String] = []
    @State private var pasteMonitor: Any?
    @State private var isDragOver = false
    @State private var sshConnections: [SSHConnection] = []
    @AppStorage(AppStorageKeys.defaultModel) var defaultModel = TaskExecutionDefaults.model
    @AppStorage(AppStorageKeys.defaultReasoningEffort) var defaultReasoningEffortRaw = ""
    @AppStorage(AppStorageKeys.defaultRuntimeID) var defaultRuntimeID = TaskExecutionDefaults.runtime.rawValue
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
    @AppStorage(AppStorageKeys.defaultTokenBudget) var defaultBudget = TaskExecutionDefaults.tokenBudget
    @AppStorage(AppStorageKeys.skipPermissions) private var globalSkipPermissions = false
    @AppStorage(AppStorageKeys.defaultAgentPolicyLevel) private var defaultAgentPolicyLevelRaw = AgentPolicyLevel.review.rawValue
    @State private var chainedGoal = ""
    @State private var heldDraftTask: AgentTask?
    // SwiftUI can render this composer again after promotion deletes its
    // draft, even when another window already selected the new task.
    var draftTask: AgentTask? {
        get { heldDraftTask?.isLive == true ? heldDraftTask : nil }
        nonmutating set { heldDraftTask = newValue }
    }
    // True only when the user genuinely touched ComposerToolbar's runtime picker
    // (never from a stored default) — mirrors TaskComposerCoordinator.applyRuntimeSwitch
    // so the launch resolver blocks instead of silently rerouting a runtime picked
    // here. Reset per composer session below.
    @State var composerRuntimeExplicitlySelected = false
    @State var composerPolicyLevelRaw = AgentPolicyLevel.review.rawValue
    // Composer-scoped skip-permissions: seeded from the global default but never
    // written back, so picking Auto for one draft does not flip the user's
    // global default or the workspace Auto/Ask pill (mirrors TaskMainView).
    @State var composerSkipPermissions = false
    @State private var useAgentTeam = false
    @State private var teamSize = 3
    @State private var slashSelectedIndex: Int = 0
    @State private var activeSlashContext: String?
    @State private var isPlanMode = false
    @State private var newTaskConsultationMode = false
    @State private var pendingPlan: TaskPlanPayload?
    // In-flight planning chat round-trips. Cancelled in `.onDisappear` so a dismissed composer
    // tears down the utility LLM subprocess instead of running it to completion for an assistant
    // reply / pending plan that only lives in this view's @State and is discarded on recreate.
    @State var chatReplyTask: Task<Void, Never>?
    @State var planGenerationTask: Task<Void, Never>?
    @State var taskCreation = NewTaskCreationRun()
    @State var worktreeSelection = NewTaskWorktreeSelection()
    @State var taskCreationError: String?
    /// The composer draft's worktree binding. Resolving it probes the
    /// repository's worktree registry on disk, so it is refreshed only when
    /// `worktreeBindingSignature` changes, never per keystroke.
    @State var cachedWorktreeBinding: TaskWorktreePayload?
    @State private var isApprovedPlanHistoryExpanded = false
    @State private var excludedSkillIDs: Set<UUID> = []
    @State var capabilitySnapshot = ComposerCapabilitySnapshot.empty
    @State var runtimeReadinessStates: [AgentRuntimeID: RuntimeReadinessState] = [:]
    @State var runtimeEligibilityPreviewState = RuntimeEligibilityPreviewState.idle
    @State private var submissionIntent = ComposerSubmissionIntent()
    // Random per session; a live-cycling prompt mutated while the user was reading it.
    @State private var newTaskPromptIndex = Int.random(in: 0..<ChatPanelView.newTaskPrompts.count)
    @FocusState private var isComposerFocused: Bool

    private var availableSkills: [Skill] {
        capabilitySnapshot.availableSkills
    }

    var selectedSkills: [Skill] {
        capabilitySnapshot.selectedSkills(excluding: excludedSkillIDs)
    }

    var hasInput: Bool {
        !messageText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var defaultRuntime: AgentRuntimeID {
        runtimeSettingsSnapshot.defaultRuntime
    }

    private var normalizedDefaultModel: String {
        runtimeSettingsSnapshot.normalizedDefaultModel
    }

    private var currentAgentPolicyLevel: AgentPolicyLevel {
        composerSkipPermissions ? .autonomous : AgentPolicyLevel.normalized(composerPolicyLevelRaw)
    }

    private func planningUtilityRuntime(for draft: AgentTask?) -> AgentUtilityRuntimeConfiguration {
        _ = roleProfileRevision
        return TaskRoleProfileStore.utilityRuntime(
            for: .planner,
            task: draft ?? draftTask,
            workspace: workspace,
            defaultRuntimeID: defaultRuntime.rawValue,
            defaultModel: normalizedDefaultModel,
            defaultBudget: defaultBudget,
            defaultPolicyLevelRaw: defaultAgentPolicyLevelRaw,
            providerSettings: providerSettingsSnapshot.providerSettings,
            cache: runtimeModelCache
        ).configuration
    }

    private var workerRoleSelection: TaskRoleProfileSelection {
        _ = roleProfileRevision
        return TaskRoleProfileStore.selection(
            for: .worker,
            defaultRuntimeID: defaultRuntime.rawValue,
            defaultModel: normalizedDefaultModel,
            defaultBudget: defaultBudget,
            defaultPolicyLevelRaw: defaultAgentPolicyLevelRaw,
            providerSettings: providerSettingsSnapshot.providerSettings,
            cache: runtimeModelCache
        )
    }

    private var composerWorkerSelection: TaskRoleProfileSelection {
        TaskComposerPolicySelection.applyingComposerPolicy(
            currentAgentPolicyLevel,
            to: workerRoleSelection,
            source: "composer_policy"
        )
    }

    private func alignDefaultModelWithRuntime() {
        defaultModel = RuntimeModelAvailability.normalizedModel(
            defaultModel,
            for: defaultRuntime,
            cache: runtimeModelCache
        )
        alignReasoningEffortWith(model: defaultModel, runtime: defaultRuntime)
    }

    /// The composer's effort pick resolved against a runtime/model pair.
    /// Empty stays nil: "let the provider decide" is a pick of its own, not a
    /// stale value to re-resolve into the model's recommended effort.
    private func composerReasoningEffort(model: String, runtime: AgentRuntimeID) -> String? {
        guard !defaultReasoningEffortRaw.isEmpty else { return nil }
        return runtimeSettingsSnapshot.normalizedReasoningEffort(
            defaultReasoningEffortRaw,
            for: model,
            runtime: runtime
        )
    }

    var composerReasoningEffort: String? {
        composerReasoningEffort(model: defaultModel, runtime: defaultRuntime)
    }

    /// `defaultReasoningEffortRaw` is one global value shared across runtimes,
    /// so a pick made for one model outlives the selection it was made for.
    /// Re-resolving it on every switch is what keeps it clearable: for a model
    /// that reports no effort options the composer hides the menu entirely,
    /// leaving the user no way to drop a value the provider would reject. An
    /// open draft moves with it for the same reason `runtimeExplicitlySelected`
    /// does — `runApprovedPlan()` submits it without a fresh `saveDraft()`.
    private func alignReasoningEffortWith(model: String, runtime: AgentRuntimeID) {
        let resolved = composerReasoningEffort(model: model, runtime: runtime)
        defaultReasoningEffortRaw = resolved ?? ""
        draftTask?.reasoningEffort = resolved
    }

    private var runtimeModelCache: RuntimeModelAvailabilityCache {
        runtimeSettingsSnapshot.runtimeModelCache
    }

    private var runtimeSettingsSnapshot: RuntimeSettingsSnapshot {
        RuntimeSettingsSnapshotStore.runtimeSnapshot(
            defaultRuntimeID: defaultRuntimeID,
            defaultModel: defaultModel,
            defaultBudget: defaultBudget,
            skipPermissions: composerSkipPermissions,
            defaultPolicyLevelRaw: defaultAgentPolicyLevelRaw,
            cachedClaudeModelsJSON: claudeAvailableModels,
            cachedCopilotModelsJSON: copilotAvailableModels,
            runtimeModelCacheRevision: runtimeModelCacheRevision,
            providerSnapshot: providerSettingsSnapshot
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

    private var showSlashMenu: Bool {
        let trimmed = messageText.trimmingCharacters(in: .whitespaces)
        return trimmed.hasPrefix("/") && !trimmed.contains(" ") && trimmed.count < 14
    }

    private var isSlashCommandInput: Bool {
        ChatPanelSlashCommandRouting.isSlashCommandInput(messageText)
    }

    private var slashOptions: [ChatPanelSlashOption] {
        ChatPanelSlashOption.matching(messageText)
    }

    private var hasConversation: Bool {
        !messages.isEmpty
    }

    private var pendingPlanInsertionMessageID: UUID? {
        guard pendingPlan != nil else { return nil }
        return messages.last(where: { $0.role == "assistant" })?.id
    }

    private var approvedDraftPlan: TaskPlanPayload? {
        guard let draftTask,
              draftTask.status == .draft else { return nil }
        let state = TaskPlanService.reconstruct(for: draftTask)
        guard state.lifecycleStatus == .approved else { return nil }
        return state.plan
    }

    private var newTaskPrompt: String {
        Self.newTaskPrompts[newTaskPromptIndex % Self.newTaskPrompts.count]
    }

    private var hasGoalModeSurface: Bool {
        !isConsultationMode && (isPlanMode || pendingPlan != nil || approvedDraftPlan != nil)
    }

    private var goalModeBinding: Binding<Bool> {
        Binding(
            get: { !isConsultationMode && isPlanMode },
            set: { enabled in
                guard !enabled || !isConsultationMode else { return }
                if enabled {
                    isPlanMode = true
                } else {
                    disableGoalModeFromUserToggle()
                }
            }
        )
    }

    private var isPlanModeActive: Bool {
        hasGoalModeSurface || isSlashCommandInput
    }

    private var goalModeHelpText: String {
        if pendingPlan != nil {
            return "Goal Mode is on. Turn it off to discard the candidate goal."
        }
        if isPlanMode {
            return "Goal Mode is on. Turn it off to run the next message directly."
        }
        return "Turn on Goal Mode to define and approve a goal before execution"
    }

    private var submitButtonTitle: String {
        if isSlashCommandInput {
            return "Send"
        }
        if hasGoalModeSurface {
            return hasConversation ? "Send" : "Plan"
        }
        return "Run"
    }

    private var submitButtonIcon: String {
        isPlanModeActive ? "arrow.up" : "bolt.fill"
    }

    private var submitButtonColor: Color {
        Stanford.lagunita
    }

    private var resolvedWorkspace: String {
        workspace?.primaryPath ?? FileManager.default.currentDirectoryPath
    }

    /// Nothing to show yet but the composer; `idleLayout` fills the rest.
    private var isIdle: Bool {
        messages.isEmpty && !isThinking && !showSpecCard && pendingPlan == nil && approvedDraftPlan == nil
    }

    private var chatLayout: some View {
        VStack(spacing: 0) {
            // Chat area — hero centered when empty, scrollable when has messages
            if isIdle {
                if let above = idleLayout.above { above } else { heroView }
            } else {
                ScrollViewReader { proxy in
                    GeometryReader { viewport in
                        ScrollView {
                            // Lazy so historical message subtrees (each hosting an
                            // AppKit selection overlay via `.textSelection`) are
                            // realized on demand instead of all up front — mirrors the
                            // sibling transcript in TaskMainView. See the UI
                            // responsiveness audit (Cluster 4).
                            LazyVStack(spacing: 10) {
                                if let approvedPlan = approvedDraftPlan,
                                   pendingPlan == nil {
                                    ApprovedPlanReadyCard(
                                        plan: approvedPlan,
                                        isHistoryExpanded: $isApprovedPlanHistoryExpanded,
                                        isPlanCanvasVisible: isPlanCanvasVisible,
                                        onOpenPlan: {
                                            if let draftTask {
                                                onOpenPlan?(draftTask)
                                            }
                                        }
                                    )
                                    .padding(.horizontal)
                                    .id("approved-plan-card")

                                    if isApprovedPlanHistoryExpanded {
                                        conversationMessages
                                    }
                                } else {
                                    conversationMessages
                                }

                                if isThinking {
                                    thinkingIndicator
                                }

                                if showSpecCard {
                                    SpecCardView(
                                        spec: $extractedSpec,
                                        chainedGoal: $chainedGoal,
                                        onCreateTask: createTaskFromSpec,
                                        onDismiss: { showSpecCard = false; extractedSpec = nil; chainedGoal = "" }
                                    )
                                    .padding(.horizontal)
                                    .id("spec-card")
                                }

                                ChatScrollMetrics.bottomSentinel(
                                    id: "chatBottom",
                                    coordinateSpace: Self.chatScrollSpace
                                )
                            }
                            .frame(maxWidth: 780)
                            .padding()
                            .frame(maxWidth: .infinity)
                        }
                        // Open pinned to the latest message and tail-follow while at the
                        // bottom. The layout-time anchor survives async draft loading
                        // without a one-shot scrollTo landing short. A standalone card
                        // (e.g. the approved-plan summary) anchors to the top instead so
                        // it doesn't float in dead space at the bottom of a tall pane.
                        .defaultScrollAnchor(chatScrollAnchor)
                        .coordinateSpace(name: Self.chatScrollSpace)
                        .onAppear {
                            // A real transcript opens pinned to the latest message;
                            // summary-only mode stays top-aligned (defaultScrollAnchor(.top)),
                            // so don't force it to the bottom here.
                            if !showsApprovedPlanSummaryOnly {
                                scrollChatToBottom(proxy, animated: false)
                            }
                        }
                        .overlay(alignment: .bottom) {
                            jumpToLatestPill(proxy: proxy)
                                .transition(.move(edge: .bottom).combined(with: .opacity))
                                .animation(.easeOut(duration: 0.18), value: isChatAtBottom)
                                .animation(.easeOut(duration: 0.18), value: hasUnseenChatActivity)
                        }
                        .onPreferenceChange(ChatBottomPositionPreferenceKey.self) { bottomMinY in
                            updateChatBottomState(bottomMinY: bottomMinY, viewportHeight: viewport.size.height)
                        }
                        .onChange(of: messages.count) {
                            handleMessageCountChange(proxy: proxy)
                        }
                        .onChange(of: showSpecCard) {
                            if showSpecCard {
                                withAnimation(.easeOut(duration: 0.2)) {
                                    proxy.scrollTo("spec-card", anchor: .bottom)
                                }
                            }
                        }
                        .onChange(of: pendingPlan?.planID) {
                            if pendingPlan != nil {
                                withAnimation(.easeOut(duration: 0.2)) {
                                    proxy.scrollTo("pending-plan-card", anchor: .bottom)
                                }
                            }
                        }
                        .onChange(of: approvedDraftPlan?.planID) {
                            if approvedDraftPlan != nil {
                                withAnimation(.easeOut(duration: 0.2)) {
                                    proxy.scrollTo("approved-plan-card", anchor: chatScrollAnchor)
                                }
                            }
                        }
                    }
                }
            }

            // Goal controls are opt-in and only appear after the user enables Goal Mode or a plan exists.
            if hasGoalModeSurface && (hasConversation || pendingPlan != nil || approvedDraftPlan != nil) && !showSpecCard {
                actionBar
            }

            // Composer
            composerView
                .composerColumn(onPage: isIdle && !idleLayout.isHero)

            if isIdle, let below = idleLayout.below { below }
        }
    }

    var body: some View {
        if draftToLoad?.isLive != false {
            liveComposer
                .onChange(of: composerFocusRequest) { focusComposerInput() }
                .onChange(of: isIdle) { onConversationChange?(!isIdle) }
                .keepsUnsentDraft(in: unsentDraft, text: $messageText, files: $attachedFiles, messageCount: messages.count)
        }
    }

    private var liveComposer: some View {
        chatLayout
        .navigationTitle(idleLayout.windowTitle(for: workspace, isDraft: draftTask != nil))
        .navigationSubtitle(idleLayout.windowSubtitle(for: workspace))
        .background {
            ComposerCapabilitySnapshotLoader(workspace: workspace) { snapshot in
                capabilitySnapshot = snapshot
            }.equatable()
        }
        .task(id: runtimeAvailabilitySignature) {
            await refreshRuntimeAvailability()
        }
        .runtimeEligibilityPreview(runtimeEligibilityPreviewRequest, state: $runtimeEligibilityPreviewState,
                                   submissionIntent: submissionIntent) { evaluatedRequest, allowed in
            guard submissionIntent.consume(evaluatedRequest: evaluatedRequest,
                                           currentRequest: runtimeEligibilityPreviewRequest,
                                           allowed: allowed) else { return }
            submitComposer()
        }
        .onAppear {
            alignDefaultModelWithRuntime()
            initializeComposerPolicyFromDefaults()
            loadSSHConnections()
            focusComposerInput()
            if let draft = draftToLoad, draft.isLive {
                loadDraftMessages(draft)
            }
            installPasteMonitor()
        }
        .onDisappear {
            removePasteMonitor()
            chatReplyTask?.cancel()
            planGenerationTask?.cancel()
            taskCreation.detach()
        }
        .onChange(of: worktreeBindingSignature, initial: true) { refreshWorktreeBinding() }
        .onChange(of: worktreeSelection.requestPayload) { submissionIntent.cancel() }
        .onChange(of: isPlanModeActive) { submissionIntent.cancel() }
        .onChange(of: sshReloadTrigger) { loadSSHConnections() }
        .onChange(of: defaultRuntimeID) { alignDefaultModelWithRuntime() }
        .onChange(of: claudeAvailableModels) { alignDefaultModelWithRuntime() }
        .onChange(of: copilotAvailableModels) { alignDefaultModelWithRuntime() }
        .onChange(of: runtimeModelCacheRevision) { alignDefaultModelWithRuntime() }
        .onChange(of: workspace?.persistentModelID) { resetForWorkspaceChange() }
    }

    private func resetForWorkspaceChange() {
        submissionIntent.cancel()
        chatReplyTask?.cancel()
        planGenerationTask?.cancel()
        isThinking = false
        activeSlashContext = nil
        let draftWorkspaceID: UUID? = draftTask?.workspace?.id
        let selectedWorkspaceID: UUID? = workspace?.id
        if draftWorkspaceID != selectedWorkspaceID { draftTask = nil }
        loadSSHConnections()
        excludedSkillIDs = []
        if !isCapabilitySnapshotCurrent { capabilitySnapshot = .empty }
        taskCreation.detach()
        worktreeSelection = NewTaskWorktreeSelection()
        taskCreationError = nil
    }

    // MARK: - Scroll behavior

    private static let chatScrollSpace = "chat-panel-scroll"

    /// The approved-plan summary with its history collapsed is a single card that reads
    /// better top-aligned than floating at the bottom of a tall pane; a real message
    /// transcript pins to the bottom (chat-style, and it overflows anyway).
    private var showsApprovedPlanSummaryOnly: Bool {
        approvedDraftPlan != nil && pendingPlan == nil && !isApprovedPlanHistoryExpanded
    }

    /// Resting scroll anchor for the chat area. Also used as the anchor for explicit
    /// `scrollTo` calls so they don't fight the resting position in summary-only mode.
    private var chatScrollAnchor: UnitPoint {
        showsApprovedPlanSummaryOnly ? .top : .bottom
    }

    /// Floating "scroll to latest" pill, shown whenever the user is scrolled away from
    /// the bottom. `hasUnseenChatActivity` only changes its emphasis. The enter/exit
    /// transition + animation live at the `.overlay` call site (on the stable slot), not
    /// here, so SwiftUI reliably animates the insertion/removal.
    @ViewBuilder
    private func jumpToLatestPill(proxy: ScrollViewProxy) -> some View {
        if !isChatAtBottom {
            ChatJumpToLatestButton(hasUnseenActivity: hasUnseenChatActivity) {
                scrollChatToBottom(proxy)
            }
        }
    }

    private func handleMessageCountChange(proxy: ScrollViewProxy) {
        // Approved-plan summary mode keeps the plan card pinned top (history collapsed),
        // matching the resting anchor so it doesn't float at the bottom of a tall pane.
        if showsApprovedPlanSummaryOnly {
            withAnimation(.easeOut(duration: 0.2)) {
                proxy.scrollTo("approved-plan-card", anchor: .top)
            }
            return
        }

        // Always follow the user's own just-sent message; otherwise only tail-follow
        // live output when the user is already at the bottom. If they've scrolled up to
        // read history, surface the jump-to-latest pill instead of yanking them down.
        if messages.last?.role == "user" || isChatAtBottom {
            scrollChatToBottom(proxy)
        } else {
            hasUnseenChatActivity = true
        }
    }

    /// Writes only on a flip. `bottomMinY` moves on every scroll tick and every
    /// streamed chunk, so assigning unconditionally invalidated this body from a
    /// preference this body publishes. `TaskMainView` already guards its copy.
    private func updateChatBottomState(bottomMinY: CGFloat, viewportHeight: CGFloat) {
        let isNowAtBottom = ChatScrollMetrics.isAtBottom(bottomMinY: bottomMinY, viewportHeight: viewportHeight)
        guard isNowAtBottom != isChatAtBottom else { return }
        isChatAtBottom = isNowAtBottom
        if isNowAtBottom { hasUnseenChatActivity = false }
    }

    private func scrollChatToBottom(_ proxy: ScrollViewProxy, animated: Bool = true) {
        hasUnseenChatActivity = false
        DispatchQueue.main.async {
            if animated {
                withAnimation(.easeOut(duration: 0.18)) {
                    proxy.scrollTo("chatBottom", anchor: .bottom)
                }
            } else {
                proxy.scrollTo("chatBottom", anchor: .bottom)
            }
        }
    }

    // MARK: - Hero (empty state)

    private var heroView: some View {
        VStack(spacing: 24) {
            AstraPulsingReticleMark(color: Color(hex: Stanford.cardinalRedLightHex))
                .frame(width: 76, height: 76)

            Text(newTaskPrompt)
                .font(Stanford.heading(28))
                .foregroundStyle(Stanford.black)
                .multilineTextAlignment(.center)
                .lineSpacing(4)
                .lineLimit(2)
                .frame(maxWidth: 720, minHeight: 84)

            if draftToLoad == nil, draftTask == nil, let workspace, let workspaceSwitcher {
                NewTaskWorkspacePickerView(current: workspace, switcher: workspaceSwitcher)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Message Bubbles

    @ViewBuilder
    private var conversationMessages: some View {
        ForEach(messages) { msg in
            if let pendingPlan,
               msg.id == pendingPlanInsertionMessageID {
                DraftPlanPreviewCard(plan: pendingPlan)
                    .padding(.horizontal)
                    .id("pending-plan-card")
            }

            messageBubble(msg)
                .id(msg.id)
        }
    }

    @ViewBuilder
    private func messageBubble(_ msg: ChatMessage) -> some View {
        if msg.role == "user" {
            ChatTranscriptUserBubble(text: msg.content, timestamp: msg.timestamp, style: .workspace)
                .contextMenu {
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(msg.content, forType: .string)
                    } label: {
                        Label("Copy", systemImage: "doc.on.doc")
                    }
                    Button {
                        messageText = msg.content
                    } label: {
                        Label("Reuse in Composer", systemImage: "arrow.uturn.up")
                    }
                }
        } else {
            // AI response — flows directly on background, no card
            VStack(alignment: .leading, spacing: 6) {
                MarkdownTextView(
                    text: msg.content,
                    maxContentWidth: Stanford.chatParagraphMaxWidth,
                    onSuggestedNextStep: pursueSuggestedNextStep
                )
                    .equatable()
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)

                if Self.shouldShowApprovePlanInlineAction(in: msg.content, hasPendingPlan: pendingPlan != nil) {
                    ChatInlineActionButton(
                        title: "Approve Plan",
                        icon: "checkmark.circle.fill",
                        help: "Approve the candidate goal and create the draft task.",
                        action: approvePendingPlan
                    )
                    .padding(.top, 2)
                }

                // Action icons + timestamp
                HStack(spacing: 14) {
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(msg.content, forType: .string)
                    } label: {
                        Image(systemName: "doc.on.doc")
                            .font(Stanford.ui(13))
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(Stanford.coolGrey)
                    .help("Copy")

                    Button {
                        messageText = msg.content
                    } label: {
                        Image(systemName: "arrow.uturn.up")
                            .font(Stanford.ui(13))
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(Stanford.coolGrey)
                    .help("Reuse in Composer")

                    Spacer()

                    Text(msg.timestamp, style: .time)
                        .font(Stanford.chatMeta())
                        .foregroundStyle(.tertiary)
                }
            }
            .contextMenu {
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(msg.content, forType: .string)
                } label: {
                    Label("Copy", systemImage: "doc.on.doc")
                }
            }
        }
    }

    private struct ChatInlineActionButton: View {
        let title: String
        let icon: String
        let help: String
        let action: () -> Void

        var body: some View {
            Button(action: action) {
                Label(title, systemImage: icon)
                    .font(Stanford.caption(11).weight(.semibold))
                    .lineLimit(1)
            }
            .buttonStyle(.plain)
            .foregroundStyle(Stanford.lagunita)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(Stanford.lagunita.opacity(0.08))
            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .stroke(Stanford.lagunita.opacity(Stanford.strokeActive), lineWidth: 1)
            )
            .help(help)
            .accessibilityLabel(title)
        }
    }

    private var thinkingIndicator: some View {
        HStack {
            HStack(spacing: 6) {
                ProgressView()
                    .controlSize(.small)
                Text("Thinking...")
                    .font(Stanford.caption(14))
                    .foregroundStyle(Stanford.coolGrey)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(Stanford.fog)
            .clipShape(RoundedRectangle(cornerRadius: 14))
            Spacer(minLength: 60)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Processing your message")
    }

    // MARK: - Action Bar

    private var actionBar: some View {
        HStack(spacing: 12) {
            Label(goalModeStatusTitle, systemImage: "target")
                .font(Stanford.caption(13).weight(.semibold))
                .foregroundStyle(Stanford.lagunita)
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(Stanford.lagunita.opacity(0.08))
                .clipShape(Capsule())
                .help("Goal Mode keeps exploration separate from approved execution.")

            Button {
                if let approvedPlan = approvedDraftPlan {
                    runApprovedPlan(approvedPlan)
                } else if pendingPlan != nil {
                    approvePendingPlan()
                } else {
                    generatePlanFromConversation()
                }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: actionBarPrimaryIcon)
                        .font(Stanford.ui(14))
                    Text(actionBarPrimaryTitle)
                        .font(Stanford.body(15))
                        .fontWeight(.medium)
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 16)
                .padding(.vertical, 9)
                .background(Stanford.lagunita)
                .clipShape(Capsule())
            }
            .buttonStyle(.plain)
            .disabled(isThinking)

            if pendingPlan != nil && approvedDraftPlan == nil {
                Button {
                    generatePlanFromConversation()
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "arrow.clockwise")
                            .font(Stanford.ui(13))
                        Text("Regenerate")
                            .font(Stanford.caption(14))
                    }
                    .foregroundStyle(Stanford.coolGrey)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                }
                .buttonStyle(.plain)
                .disabled(isThinking)
            }

            Button {
                guard NewTaskWorktreeComposerFlow.discardDraft(draftTask, modelContext: modelContext, resourceQueue: taskQueue, delete: { draft in
                    try TaskEventOwnership.deleteOrThrow(draft, in: modelContext)
                }) else { return }
                draftTask = nil
                messages = []
                attachedFiles = []
                extractedSpec = nil
                showSpecCard = false
                pendingPlan = nil
                isApprovedPlanHistoryExpanded = false
                activeSlashContext = nil
                isPlanMode = false
                composerRuntimeExplicitlySelected = false
                resetWorktreeTaskChoice()
                taskCreationError = nil
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "arrow.counterclockwise")
                        .font(Stanford.ui(13))
                    Text("Start Over")
                        .font(Stanford.caption(14))
                }
                .foregroundStyle(Stanford.coolGrey)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
            }
            .buttonStyle(.plain)
            .disabled(isThinking || isPreparingWorktree)

            Spacer()
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
        .background(Stanford.fog.opacity(0.5))
    }

    private var goalModeStatusTitle: String {
        if approvedDraftPlan != nil {
            return "Goal Approved"
        }
        if pendingPlan != nil {
            return "Candidate Goal"
        }
        return "Goal Mode"
    }

    private var actionBarPlanMode: TaskPlanExecutionMode {
        // Prefer the draft task's runtime (the worker role selection can
        // differ from the composer default) so the label matches the mode
        // that will actually execute.
        if let draftTask {
            return PlanCheckpointPolicy.executionMode(for: draftTask, skipPermissions: composerSkipPermissions)
        }
        return PlanCheckpointPolicy.executionMode(
            runtime: AgentRuntimeID(rawValue: defaultRuntimeID) ?? TaskExecutionDefaults.runtime,
            skipPermissions: composerSkipPermissions
        )
    }

    private var actionBarPrimaryTitle: String {
        if approvedDraftPlan != nil {
            if composerSkipPermissions { return "Run Full Plan" }
            return actionBarPlanMode == .fullPlan ? "Run Plan with Live Approvals" : "Approve Next Step"
        }
        if pendingPlan != nil {
            return "Approve Plan"
        }
        return "Define Goal"
    }

    private var actionBarPrimaryIcon: String {
        if approvedDraftPlan != nil {
            if composerSkipPermissions { return "play.fill" }
            return actionBarPlanMode == .fullPlan ? "play.circle.fill" : "checkmark.circle.fill"
        }
        if pendingPlan != nil {
            return "checkmark.circle.fill"
        }
        return "sparkles"
    }

    static func shouldShowApprovePlanInlineAction(in content: String, hasPendingPlan: Bool) -> Bool {
        guard hasPendingPlan else { return false }
        return content.range(of: "approve plan", options: [.caseInsensitive, .diacriticInsensitive]) != nil
    }

    // MARK: - Composer

    private var composerView: some View {
        VStack(spacing: 0) {
            VStack(spacing: 0) {
                NewTaskWorktreeDockView(
                    workspace: workspace,
                    draft: composerDraft,
                    pinOwner: NewTaskWorktreeComposerFlow.liveDraft(draftToLoad, in: workspace),
                    allowsChoice: allowsWorktreeChoice,
                    binding: worktreeBinding,
                    isPreparing: isPreparingWorktree,
                    problem: taskCreationError,
                    selection: $worktreeSelection,
                    onCancel: cancelTaskCreation
                )

                NewTaskPageComposerLine(workspace: workspace)
                if !attachedFiles.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(attachedFiles, id: \.self) { file in
                                fileChip(file)
                            }
                        }
                        .padding(.horizontal, TaskComposerPresentation.inputHorizontalPadding)
                        .padding(.top, 16)
                        .padding(.bottom, 6)
                    }
                }

                TextField("Describe a task or ask a question...", text: $messageText,
                          prompt: isIdle ? idleLayout.prompt(for: workspace) : nil, axis: .vertical)
                    .textFieldStyle(.plain)
                    .font(Stanford.chatBody())
                    .lineLimit(TaskComposerPresentation.inputLineLimit)
                    .focused($isComposerFocused)
                    .padding(.horizontal, TaskComposerPresentation.inputHorizontalPadding)
                    .padding(.top, attachedFiles.isEmpty ? TaskComposerPresentation.inputTopPadding : TaskComposerPresentation.inputTopPaddingWithAttachments)
                    .padding(.bottom, TaskComposerPresentation.inputBottomPadding)
                    .composerInput(focus: $isComposerFocused) {
                        submitComposer()
                    }
                    .accessibilityIdentifier("ComposerInput")
                    .onChange(of: messageText) {
                        // Reset selection when filter changes
                        slashSelectedIndex = 0
                        // Covers the typing window, which the thread view model's
                        // streaming-only stall sampler never saw. See the probe.
                        ComposerTypingStallProbe.shared.noteTyping()
                    }
                    .onKeyPress(.upArrow) {
                        guard showSlashMenu && !slashOptions.isEmpty else { return .ignored }
                        slashSelectedIndex = (slashSelectedIndex - 1 + slashOptions.count) % slashOptions.count
                        return .handled
                    }
                    .onKeyPress(.downArrow) {
                        guard showSlashMenu && !slashOptions.isEmpty else { return .ignored }
                        slashSelectedIndex = (slashSelectedIndex + 1) % slashOptions.count
                        return .handled
                    }
                    .onKeyPress(.escape) {
                        guard showSlashMenu else { return .ignored }
                        messageText = ""
                        return .handled
                    }

                ComposerSubmissionStatus(intent: submissionIntent)

                ComposerToolbar(
                    model: defaultModel,
                    reasoningEffort: composerReasoningEffort,
                    runtimeID: defaultRuntimeID,
                    submissionRuntimeID: TaskRoleProfileStore.effectiveRuntime(for: .worker, defaultRuntime: defaultRuntime).rawValue,
                    budget: defaultBudget,
                    skills: selectedSkills,
                    availableSkills: availableSkills,
                    workspace: workspace,
                    runtimeReadinessStates: runtimeReadinessStates,
                    runtimeEligibilityPreviewState: runtimeEligibilityPreviewState, runtimeEligibilityPreviewSignature: runtimeEligibilityPreviewRequest.signature,
                    isRunning: isThinking || isPreparingWorktree,
                    hasInput: hasInput && canSubmitWorktreeSelection,
                    onAttachFile: { attachFile() },
                    onPasteClipboard: { smartPaste() },
                    onSend: { submitComposer() },
                    onModelChange: { model in
                        defaultModel = model
                        alignReasoningEffortWith(model: model, runtime: defaultRuntime)
                    },
                    onReasoningEffortChange: { effort in
                        defaultReasoningEffortRaw = effort ?? ""
                        // Same reason as runtimeExplicitlySelected below: the
                        // draft is submitted without a fresh saveDraft().
                        draftTask?.reasoningEffort = effort
                    },
                    onRuntimeChange: { runtime, requestedModel in
                        let previousRuntime = defaultRuntimeID
                        let previousModel = defaultModel
                        defaultRuntimeID = runtime
                        composerRuntimeExplicitlySelected = true
                        // runApprovedPlan() reads draftTask directly with no fresh saveDraft(),
                        // so a pick landing after the draft exists must land here too.
                        draftTask?.runtimeExplicitlySelected = true
                        let resolved = AgentRuntimeAdapterRegistry.registeredRuntime(rawValue: runtime)
                        let resolvedModel = RuntimeModelAvailability.modelForRuntimeSwitch(
                            currentModel: requestedModel ?? defaultModel,
                            to: resolved,
                            cache: runtimeModelCache
                        )
                        defaultModel = resolvedModel
                        alignReasoningEffortWith(model: resolvedModel, runtime: resolved)
                        AppLogger.breadcrumb(action: "new_task_runtime_changed", category: "UI", fields: [
                            "source": "new_task_composer",
                            "previous_runtime": previousRuntime,
                            "runtime": runtime,
                            "previous_model": previousModel,
                            "model": resolvedModel,
                            "model_changed": String(previousModel != resolvedModel),
                            "workspace_id": workspace?.id.uuidString ?? "none"
                        ])
                    },
                    // A draft restored from a task that already ran carries its
                    // conversation, so it gets the same acknowledgement gate.
                    sensitiveDataSwitchGuard: draftTask.map(TaskComposerCoordinator.sensitiveDataSwitchGuard(for:)),
                    onBudgetChange: { defaultBudget = $0 },
                    onRemoveSkill: { skill in
                        excludedSkillIDs.insert(skill.id)
                        AppLogger.breadcrumb(action: "new_task_skill_removed", category: "UI", fields: [
                            "source": "new_task_composer",
                            "skill_id": skill.id.uuidString,
                            "skill_name": skill.name,
                            "runtime": defaultRuntimeID,
                            "workspace_id": workspace?.id.uuidString ?? "none"
                        ])
                    },
                    onToggleSkill: { skill, enable in
                        if enable {
                            excludedSkillIDs.remove(skill.id)
                        } else {
                            excludedSkillIDs.insert(skill.id)
                        }
                        AppLogger.breadcrumb(action: enable ? "new_task_skill_enabled" : "new_task_skill_disabled", category: "UI", fields: [
                            "source": "new_task_composer",
                            "skill_id": skill.id.uuidString,
                            "skill_name": skill.name,
                            "runtime": defaultRuntimeID,
                            "workspace_id": workspace?.id.uuidString ?? "none"
                        ])
                    },
                    onManageSkills: onManageSkills,
                    skipPermissions: $composerSkipPermissions,
                    policyLevelRaw: $composerPolicyLevelRaw,
                    useAgentTeam: $useAgentTeam,
                    teamSize: $teamSize,
                    isPlanMode: goalModeBinding,
                    isPlanModeDisabled: isSlashCommandInput || isConsultationMode,
                    planModeHelp: isConsultationMode ? "Choose Work to use Goal Mode." : goalModeHelpText,
                    onPolicyLevelChange: { level in
                        if let draftTask {
                            recordPolicySelection(on: draftTask, level: level, source: "new_task_composer")
                        }
                    },
                    consultationMode: consultationModeBinding, consultationTask: composerDraft,
                    submitIcon: submitButtonIcon,
                    submitTitle: submitButtonTitle,
                    submitColor: submitButtonColor,
                    showSecurityGate: true,
                    showPermissionControls: true,
                    sshConnections: sshConnections
                )
            }
            .background(isComposerFocused ? Stanford.composerSurfaceFocused : Stanford.composerSurface)
            .clipShape(RoundedRectangle(cornerRadius: 18))
            .overlay(
                RoundedRectangle(cornerRadius: 18)
                    .stroke(isDragOver || isComposerFocused ? Stanford.lagunita.opacity(Stanford.strokeFocus) : Stanford.borderRest, lineWidth: isDragOver || isComposerFocused ? Stanford.strokeFocusWidth : 1)
            )
            .overlay(alignment: slashMenuOpensDown ? .bottomLeading : .topLeading) {
                if showSlashMenu && !slashOptions.isEmpty {
                    slashMenuView
                        .offset(x: 4, y: slashMenuOpensDown ? slashMenuHeight + 8 : -slashMenuHeight - 8)
                }
            }
            .padding(.horizontal, 22)
            .padding(.vertical, 14)
            .onDrop(of: [.fileURL], isTargeted: $isDragOver) { providers in
                for provider in providers {
                    _ = provider.loadObject(ofClass: URL.self) { url, _ in
                        if let url {
                            DispatchQueue.main.async {
                                if !attachedFiles.contains(url.path) {
                                    attachedFiles.append(url.path)
                                }
                            }
                        }
                    }
                }
                return true
            }
        }
    }

    // MARK: - Actions

    private func focusComposerInput() {
        DispatchQueue.main.async {
            isComposerFocused = true
        }
    }

    private func refreshRuntimeAvailability() async {
        let states = await RuntimeProviderAvailabilityService().states(
            configuration: runtimeAvailabilityConfiguration, cache: .shared
        )
        // SwiftUI's .task(id:) cancels this when the view goes away or the signature changes. A
        // cancelled refresh returns no states (its killed probes would all read as blocked), so
        // anything short of a full map is not an answer: keep the previous states until the
        // replacement task completes rather than dropping providers from the menu.
        // Cancellation can also arrive after the service answers, while
        // this continuation is waiting to resume on the UI actor.
        guard !Task.isCancelled, states.count == AgentRuntimeAdapterRegistry.runtimeIDs.count else { return }
        runtimeReadinessStates = states
        alignDefaultRuntimeWithAvailability()
    }

    private func alignDefaultRuntimeWithAvailability() {
        let usableRuntimes = RuntimeProviderAvailabilityService.usableRuntimes(from: runtimeReadinessStates)
        if !composerRuntimeExplicitlySelected, !usableRuntimes.isEmpty {
            let runtime = AgentRuntimeAdapterRegistry.registeredRuntime(rawValue: defaultRuntimeID)
            if !usableRuntimes.contains(runtime), let replacement = usableRuntimes.first {
                defaultRuntimeID = replacement.rawValue
            }
        }
        alignDefaultModelWithRuntime()
    }

    private func logChatCapabilityContext(source: String, level: LogLevel = .info, traceID: String? = nil) {
        var fields = CapabilityAudit.chatContextFields(
            source: source,
            workspace: workspace,
            availableSkills: availableSkills,
            selectedSkills: selectedSkills,
            excludedSkillIDs: excludedSkillIDs
        )
        if let traceID { fields["trace_id"] = traceID }
        fields["runtime"] = defaultRuntimeID
        fields["model"] = defaultModel
        AppLogger.audit(.capabilityChatContext, category: "UI", fields: fields, level: level, fieldMaxLength: 240)
    }

    private func taskCreatedAuditFields(source: String, task: AgentTask) -> [String: String] {
        var fields = CapabilityAudit.taskContextFields(source: source, task: task)
        fields["model"] = task.model
        return fields
    }

    private func baseNewTaskSkillContext(for task: AgentTask?) -> String {
        var skillCtx = scopedSelectedSkills(forTaskText: messageText, inputs: attachedFiles).map { skill in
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
        }.joined(separator: "\n\n")

        if let wsObj = task?.workspace ?? workspace, !wsObj.additionalPaths.isEmpty {
            let folders = task.map { TaskWorkspaceAccess(task: $0).runtimeWorkspaceFolders }
                ?? WorkspacePathPresentation.descriptors(
                primaryPath: wsObj.primaryPath,
                additionalPaths: wsObj.additionalPaths
            )
            let readOnlyPaths = Set(task.map { TaskWorkspaceAccess(task: $0).runtimeReadOnlyWorkspaceFolders.map(\.path) } ?? [])
            let pathList = folders.map { descriptor -> String in
                let readOnly = readOnlyPaths.contains(descriptor.path) ? " (read-only)" : ""
                return "- \(descriptor.roleLabel) \(descriptor.title)\(readOnly): \(descriptor.path)"
            }.joined(separator: "\n")
            skillCtx += (skillCtx.isEmpty ? "" : "\n\n") + "Workspace folders (configured by user):\n\(pathList)\n\nThese folders are part of this workspace. When the user refers to any of these folder names, they mean these paths. You can browse and read files in them."
        }

        if !attachedFiles.isEmpty {
            let fileList = attachedFiles.map { "- \($0)" }.joined(separator: "\n")
            skillCtx += (skillCtx.isEmpty ? "" : "\n\n") + "Attached files/folders (dragged by user):\n\(fileList)\n\nThe user has attached these paths. When they refer to \"this folder\" or \"this file\", they mean these paths."
        }

        return skillCtx
    }

    private func scopedSelectedSkills(forTaskText taskText: String, inputs: [String] = []) -> [Skill] {
        ComposerTaskProjection.scopedSkills(
            selectedSkills, forTaskText: taskText, inputs: inputs, workspace: workspace
        )
    }

    private func canSubmitComposerOrWait() -> Bool {
        submissionIntent.canSubmitOrWait(request: runtimeEligibilityPreviewRequest,
                                         state: runtimeEligibilityPreviewState,
                                         canExecute: selectedComposerRuntimeCanExecuteRequest)
    }

    private func submitComposer() {
        // The worktree on disk may have changed since the binding was cached.
        refreshWorktreeBinding()
        guard !isThinking, !isPreparingWorktree, canSubmitWorktreeSelection else { return }
        if showSlashMenu && !slashOptions.isEmpty {
            selectSlashOption(slashOptions[slashSelectedIndex])
        } else if isPlanModeActive {
            sendMessage()
        } else {
            quickRun()
        }
    }

    /// Send message → start or continue the provider-assisted conversation
    private func sendMessage() {
        let input = messageText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !input.isEmpty, isCapabilitySnapshotCurrent,
              !isThinking, !isPreparingWorktree, canSubmitWorktreeSelection, !refusesArchivedWorkspace() else { return }
        taskCreationError = nil

        // Check for slash commands — route through the provider conversation with context
        let lower = input.lowercased()

        // /remember — direct action, no provider call needed
        if lower == "/remember" || lower.hasPrefix("/remember ") {
            let memoryText = String(input.dropFirst("/remember".count)).trimmingCharacters(in: .whitespacesAndNewlines)
            messages.append(ChatMessage(role: "user", content: input))
            messageText = ""
            if memoryText.isEmpty {
                messages.append(ChatMessage(role: "assistant", content: "Usage: `/remember <fact>` — saves a memory to this workspace.\n\nExample: `/remember This project uses Python 3.11 and Poetry for dependency management`"))
            } else if let ws = workspace {
                ws.memories.append(memoryText)
                ws.updatedAt = Date()
                messages.append(ChatMessage(role: "assistant", content: "Saved to workspace memories:\n\n> \(memoryText)\n\nThis will be included in all future task prompts for **\(ws.name)**."))
            } else {
                messages.append(ChatMessage(role: "assistant", content: "No workspace selected — memories are workspace-scoped."))
            }
            chatReplyTask = Task { @MainActor in
                do {
                    _ = try await saveDraft()
                } catch {
                    reportTaskCreationError(error)
                }
            }
            return
        }

        if let slashType = ChatPanelSlashCommandRouting.providerContextCommand(for: input) {
            // Build context for the slash command
            let slashContext = buildSlashContext(for: slashType)
            if let slashContext {
                activeSlashContext = slashContext
            }

            // For /template with no templates, bail early
            if slashType == "/template" && (workspace?.templates ?? []).isEmpty {
                messages.append(ChatMessage(role: "user", content: input))
                messageText = ""
                messages.append(ChatMessage(role: "assistant", content: "No templates available in this workspace yet. Create one in **Configure > Templates** first."))
                return
            }

            // Fall through to the normal provider conversation — the slash context
            // will be injected into the system prompt
        }

        if let mcpTurn = MCPInstallChatCommand.installTurnOutcome(input: input, hasWorkspace: workspace != nil) {
            messages.append(ChatMessage(role: "user", content: input)); messageText = ""
            messages.append(ChatMessage(role: "assistant", content: mcpTurn.assistantMessage))
            if let request = mcpTurn.request { onStartMCPInstallReview?(request) }
            return
        }
        if let appStudioRequest = WorkspaceAppChatCommand.launchRequest(input: input) {
            messages.append(ChatMessage(role: "user", content: input)); messageText = ""
            guard workspace != nil else { messages.append(ChatMessage(role: "assistant", content: "Select a workspace first — Workspace Apps are workspace-scoped.")); return }
            onStartWorkspaceAppStudio?(appStudioRequest.initialPrompt); return
        }
        guard canSubmitComposerOrWait() else { return }
        // /recap — one-shot prose summary for resuming later. Injected into skillCtx
        // for this message only; does not use activeSlashContext (no ongoing wizard).
        let recapContext: String? = (lower == "/recap" || lower.hasPrefix("/recap "))
            ? buildRecapContext()
            : nil
        let shouldUseGoalMode = !isConsultationMode && isPlanMode && activeSlashContext == nil && recapContext == nil

        messages.append(ChatMessage(role: "user", content: input))
        messageText = ""
        isThinking = true
        let traceID = AuditTrace.make(shouldUseGoalMode ? "new-task-plan-chat" : "new-task-chat")

        let conversationHistory = messages.map { (role: $0.role, content: $0.content) }
        let ws = resolvedWorkspace
        let slashContext = activeSlashContext
        AppLogger.breadcrumb(action: "new_task_chat_sent", category: "UI", traceID: traceID, fields: [
            "source": shouldUseGoalMode ? "new_task_plan_chat" : "new_task_chat",
            "runtime": defaultRuntimeID,
            "model": defaultModel,
            "workspace_id": workspace?.id.uuidString ?? "none",
            "selected_skill_count": String(selectedSkills.count),
            "message_length": String(input.count)
        ])
        logChatCapabilityContext(source: shouldUseGoalMode ? "new_task_plan_chat" : "new_task_chat", traceID: traceID)

        chatReplyTask?.cancel()
        chatReplyTask = Task { @MainActor in
            defer { if !Task.isCancelled { isThinking = false } }
            do {
                let planningDraft = try await saveDraft()
                try Task.checkCancellation()
                guard !shouldUseGoalMode || !isConsultationMode else { return }
                if shouldUseGoalMode, let planningDraft {
                    try await ensurePlanningWorktree(for: planningDraft)
                    guard planningDraft.isLive else { return }
                    let selection = TaskRoleProfileStore.selection(
                        for: .planner,
                        task: planningDraft,
                        defaultRuntimeID: defaultRuntime.rawValue,
                        defaultModel: normalizedDefaultModel,
                        defaultBudget: defaultBudget,
                        defaultPolicyLevelRaw: defaultAgentPolicyLevelRaw,
                        providerSettings: providerSettingsSnapshot.providerSettings,
                        cache: runtimeModelCache
                    )
                    TaskRoleProfileStore.recordSelected(selection, task: planningDraft, modelContext: modelContext)
                }
                var skillCtx = baseNewTaskSkillContext(for: planningDraft)
                if let slashContext {
                    skillCtx += (skillCtx.isEmpty ? "" : "\n\n") + "SLASH COMMAND CONTEXT:\n" + slashContext
                }
                if let recapContext {
                    skillCtx += (skillCtx.isEmpty ? "" : "\n\n") + "RECAP COMMAND:\n" + recapContext
                }
                if shouldUseGoalMode {
                    skillCtx += (skillCtx.isEmpty ? "" : "\n\n") + newTaskPlanInstructions()
                }
                let result = await SpecEngine.chat(
                    messages: conversationHistory,
                    workspacePath: planningDraft.map { TaskWorkspaceAccess(task: $0).codeWorkingDirectory } ?? ws,
                    skillContext: skillCtx,
                    utilityRuntime: planningUtilityRuntime(for: planningDraft)
                )
                try Task.checkCancellation()
                guard planningDraft?.isLive != false, workspace?.isArchived != true else { return }
                isThinking = false
                switch result {
                case .success(let response):
                    let visibleResponse = shouldUseGoalMode
                        ? TaskPlanService.userVisiblePlanningText(from: response)
                        : response
                    messages.append(ChatMessage(role: "assistant", content: visibleResponse))
                    if shouldUseGoalMode,
                       let draft = planningDraft ?? draftTask {
                        preparePendingPlan(from: response, fallbackGoal: input, on: draft)
                    }
                    handleSlashAction(in: response)
                case .failure(let error):
                    messages.append(ChatMessage(role: "assistant", content: "Sorry, I encountered an error: \(error.localizedDescription)"))
                }
                _ = try await saveDraft()
            } catch {
                reportTaskCreationError(error)
            }
        }
    }
    /// Quick run: create task directly from input text and run immediately
    private func quickRun() {
        let input = messageText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !input.isEmpty,
              !isThinking, !isPreparingWorktree, canSubmitWorktreeSelection else { return }
        guard canSubmitComposerOrWait() else { return }
        let traceID = AuditTrace.make("quick-run")
        let workerSelection = composerWorkerSelection
        let runtime = workerSelection.profile.runtime
        let model = workerSelection.profile.model
        AppLogger.breadcrumb(action: "quick_run_clicked", category: "UI", traceID: traceID, fields: [
            "source": "quick_run",
            "runtime": runtime.rawValue,
            "model": model,
            "workspace_id": workspace?.id.uuidString ?? "none",
            "selected_skill_count": String(scopedSelectedSkills(forTaskText: input, inputs: attachedFiles).count),
            "message_length": String(input.count)
        ])

        let taskSkills = scopedSelectedSkills(forTaskText: input, inputs: attachedFiles)
        let task = AgentTask(
            title: String(input.prefix(60)),
            goal: input,
            workspace: workspace,
            tokenBudget: workerSelection.profile.tokenBudget,
            model: model,
            runtime: runtime
        )
        task.inputs = attachedFiles
        TaskWorkspaceConsultationPolicy.apply(isConsultationMode, to: task)
        task.skills = AgentTask.storableSkills(taskSkills, in: task.workspace)
        TaskCapabilitySnapshotter.capture(for: task)
        task.useAgentTeam = useAgentTeam
        task.teamSize = teamSize
        task.runtimeExplicitlySelected = composerRuntimeExplicitlySelected
        task.reasoningEffort = composerReasoningEffort(model: model, runtime: runtime)

        performTaskCreation {
            try await NewTaskWorktreeComposerFlow.prepareAndSubmit(task, consultationSelection: { isConsultationMode }) {
                try await prepareTaskCheckout(task)
            } submit: {
                TaskStateMachine.enqueueFromChatSubmission(task, modelContext: modelContext)
                modelContext.insert(task)
                TaskRoleProfileStore.recordSelected(workerSelection, task: task, modelContext: modelContext)
                recordPolicySelection(on: task, level: currentAgentPolicyLevel, source: "quick_run")
                saveConversationAsEvents(on: task)
                guard case .success = ExecutionRequestSubmissionService.submitInitial(for: task, into: modelContext) else {
                    draftTask = try TaskWorktreeService.recoverFailedSubmission(
                        task: task, existingDraft: composerDraft, modelContext: modelContext
                    )
                    taskCreationError = "ASTRA could not save the execution request. Your task has not been launched."
                    return
                }
                var auditFields = taskCreatedAuditFields(source: "quick_run", task: task)
                auditFields["trace_id"] = traceID
                auditFields["use_agent_team"] = String(useAgentTeam)
                auditFields["team_size"] = String(teamSize)
                AppLogger.audit(.taskCreated, category: "UI", taskID: task.id, fields: auditFields, fieldMaxLength: 240)
                try promoteDraft(to: task)
                messageText = ""
                messages = []
                attachedFiles = []
                pendingPlan = nil
                isApprovedPlanHistoryExpanded = false
                isPlanMode = false
                resetWorktreeTaskChoice()

                onQuickRun?(task)
            }
        }
    }

    /// Generate a concrete plan candidate from the full planning conversation.
    private func generatePlanFromConversation() {
        guard !isConsultationMode, !messages.isEmpty, !isThinking, !isPreparingWorktree, canSubmitWorktreeSelection,
              !refusesArchivedWorkspace() else { return }

        isThinking = true
        taskCreationError = nil
        let traceID = AuditTrace.make("new-task-plan-generation")
        AppLogger.breadcrumb(action: "new_task_plan_generation_clicked", category: "UI", traceID: traceID, fields: [
            "source": "new_task_plan_generation",
            "runtime": defaultRuntimeID,
            "model": defaultModel,
            "workspace_id": workspace?.id.uuidString ?? "none",
            "selected_skill_count": String(selectedSkills.count),
            "message_count": String(messages.count)
        ])
        let conversationHistory = messages.map { (role: $0.role, content: $0.content) } + [
            (
                role: "user",
                content: "Define the executable goal and final execution plan now. Include exactly one ASTRA_PLAN structured plan line first for ASTRA to parse. After that, add any short clarification questions or assumptions the user may want to refine before approval."
            )
        ]
        let ws = resolvedWorkspace
        logChatCapabilityContext(source: "new_task_plan_generation", traceID: traceID)
        planGenerationTask?.cancel()
        planGenerationTask = Task { @MainActor in
            defer { if !Task.isCancelled { isThinking = false } }
            do {
                let planningDraft = try await saveDraft()
                try Task.checkCancellation()
                guard !isConsultationMode else { return }
                if let planningDraft {
                    try await ensurePlanningWorktree(for: planningDraft)
                    guard planningDraft.isLive else { return }
                    let selection = TaskRoleProfileStore.selection(
                        for: .planner,
                        task: planningDraft,
                        defaultRuntimeID: defaultRuntime.rawValue,
                        defaultModel: normalizedDefaultModel,
                        defaultBudget: defaultBudget,
                        defaultPolicyLevelRaw: defaultAgentPolicyLevelRaw,
                        providerSettings: providerSettingsSnapshot.providerSettings,
                        cache: runtimeModelCache
                    )
                    TaskRoleProfileStore.recordSelected(selection, task: planningDraft, modelContext: modelContext)
                }
                var skillContext = baseNewTaskSkillContext(for: planningDraft)
                skillContext += (skillContext.isEmpty ? "" : "\n\n") + newTaskPlanInstructions()
                let result = await SpecEngine.chat(
                    messages: conversationHistory,
                    workspacePath: planningDraft.map { TaskWorkspaceAccess(task: $0).codeWorkingDirectory } ?? ws,
                    skillContext: skillContext,
                    utilityRuntime: planningUtilityRuntime(for: planningDraft)
                )
                try Task.checkCancellation()
                guard planningDraft?.isLive != false, workspace?.isArchived != true else { return }
                isThinking = false
                switch result {
                case .success(let response):
                    messages.append(ChatMessage(role: "assistant", content: TaskPlanService.userVisiblePlanningText(from: response)))
                    if let draft = try await saveDraft() {
                        preparePendingPlan(from: response, fallbackGoal: draft.goal, on: draft, allowFallback: true)
                    }
                case .failure(let error):
                    messages.append(ChatMessage(role: "assistant", content: "Failed to generate a plan: \(error.localizedDescription). Try describing the task differently."))
                }
                _ = try await saveDraft()
            } catch {
                reportTaskCreationError(error)
            }
        }
    }

    private func approvePendingPlan() {
        guard !isConsultationMode, var plan = pendingPlan else { return }
        performTaskCreation {
            guard let task = try await saveDraft(), !TaskWorkspaceConsultationPolicy.isEnabled(for: task) else { return }
            task.inputs = ComposerAttachments.inputs(task.inputs, replacingPathsWith: attachedFiles)

            if let existingPlan = TaskPlanService.reconstruct(for: task).plan {
                plan.planID = existingPlan.planID
            }

            recordPlanConversationEvents(on: task)
            TaskPlanService.recordCreated(plan, task: task, modelContext: modelContext)
            TaskPlanService.recordApproved(plan, task: task, modelContext: modelContext)
            task.title = plan.title
            task.goal = plan.goal.isEmpty ? task.goal : plan.goal
            try WorkspacePersistenceCoordinator.saveAndAutoExportOrThrow(workspace: task.workspace, modelContext: modelContext)
            pendingPlan = nil
            isApprovedPlanHistoryExpanded = false
            isPlanMode = false
            onTaskCreated?(task)
            showPlanCanvasIfNeeded(for: task)
        }
    }

    private func disableGoalModeFromUserToggle() {
        isPlanMode = false
        if pendingPlan != nil {
            pendingPlan = nil
            isApprovedPlanHistoryExpanded = false
            if let task = draftTask {
                task.updatedAt = Date()
                WorkspacePersistenceCoordinator.saveAndAutoExport(workspace: task.workspace, modelContext: modelContext)
            }
        }
    }

    private func runApprovedPlan(_ plan: TaskPlanPayload, worktreeReady: Bool = false) {
        guard !isConsultationMode, let task = draftTask,
              task.status != .running, worktreeReady || !isPreparingWorktree, !refusesArchivedWorkspace() else { return }

        if let readOnlyReason = TaskForkPolicyService.readOnlyReason(for: task) {
            TaskForkPolicyService.recordReadOnlyBlock(
                readOnlyReason,
                for: task,
                modelContext: modelContext
            )
            return
        }
        // The draft itself becomes the task, so it gets its worktree first.
        if !worktreeReady, requestedWorktree != nil {
            performTaskCreation {
                try await ensurePlanningWorktree(for: task)
                runApprovedPlan(plan, worktreeReady: true)
            }
            return
        }

        task.inputs = ComposerAttachments.inputs(task.inputs, replacingPathsWith: attachedFiles)
        let mode = PlanCheckpointPolicy.executionMode(for: task, skipPermissions: composerSkipPermissions)
        let runtimeExplicitlySelected = TaskComposerCoordinator.explicitRuntimeSelection(existing: task.runtimeExplicitlySelected,
                                                                                          composerFlagged: composerRuntimeExplicitlySelected)
        guard case .success(let submission) = ExecutionRequestSubmissionService.submitPlan(
            plan: plan,
            mode: mode,
            mutation: .newTask(
                title: plan.title,
                goal: plan.goal.isEmpty ? plan.title : plan.goal,
                runtimeExplicitlySelected: runtimeExplicitlySelected
            ),
            for: task,
            into: modelContext
        ) else { return }
        pendingPlan = nil
        isApprovedPlanHistoryExpanded = false
        isPlanMode = false
        onTaskCreated?(task)
        showPlanCanvasIfNeeded(for: task)

        taskQueue?.signalExecutionRequest(id: submission.requestID, task: task, modelContext: modelContext)
    }

    private func showPlanCanvasIfNeeded(for task: AgentTask) {
        guard !isPlanCanvasVisible else { return }
        onOpenPlan?(task)
    }

    /// Create task from extracted spec
    private func createTaskFromSpec() {
        guard let spec = extractedSpec else { return }
        let traceID = AuditTrace.make("conversation-spec")
        let workerSelection = composerWorkerSelection
        let runtime = workerSelection.profile.runtime
        let model = workerSelection.profile.model
        AppLogger.breadcrumb(action: "create_task_from_spec_clicked", category: "UI", traceID: traceID, fields: [
            "source": "conversation_spec",
            "runtime": runtime.rawValue,
            "model": model,
            "workspace_id": workspace?.id.uuidString ?? "none",
            "selected_skill_count": String(scopedSelectedSkills(forTaskText: spec.goal, inputs: spec.inputs + attachedFiles).count),
            "inputs_count": String(spec.inputs.count + attachedFiles.count),
            "criteria_count": String(spec.acceptanceCriteria.count)
        ])

        let taskSkills = scopedSelectedSkills(forTaskText: spec.goal, inputs: spec.inputs + attachedFiles)
        let task = AgentTask(
            title: spec.title,
            goal: spec.goal,
            workspace: workspace,
            tokenBudget: workerSelection.profile.tokenBudget,
            model: model,
            runtime: runtime
        )
        task.inputs = spec.inputs + attachedFiles
        task.constraints = spec.constraints
        TaskWorkspaceConsultationPolicy.apply(isConsultationMode, to: task)
        task.acceptanceCriteria = spec.acceptanceCriteria
        task.skills = AgentTask.storableSkills(taskSkills, in: task.workspace)
        TaskCapabilitySnapshotter.capture(for: task)
        task.chainedGoal = chainedGoal
        task.useAgentTeam = useAgentTeam
        task.teamSize = teamSize
        task.runtimeExplicitlySelected = composerRuntimeExplicitlySelected
        task.reasoningEffort = composerReasoningEffort(model: model, runtime: runtime)

        performTaskCreation {
            try await NewTaskWorktreeComposerFlow.prepareAndSubmit(task, consultationSelection: { isConsultationMode }) {
                try await prepareTaskCheckout(task)
            } submit: {
                TaskStateMachine.enqueueFromChatSubmission(task, modelContext: modelContext)
                modelContext.insert(task)
                TaskRoleProfileStore.recordSelected(workerSelection, task: task, modelContext: modelContext)
                recordPolicySelection(on: task, level: currentAgentPolicyLevel, source: "conversation_spec")

                // Persist conversation history as events so it survives draft→queued→draft transitions
                saveConversationAsEvents(on: task)

                guard case .success = ExecutionRequestSubmissionService.submitInitial(for: task, into: modelContext) else {
                    draftTask = try TaskWorktreeService.recoverFailedSubmission(
                        task: task, existingDraft: composerDraft, modelContext: modelContext
                    )
                    taskCreationError = "ASTRA could not save the execution request. Your task has not been launched."
                    return
                }
                var auditFields = taskCreatedAuditFields(source: "conversation_spec", task: task)
                auditFields["trace_id"] = traceID
                auditFields["inputs_count"] = String(task.inputs.count)
                auditFields["criteria_count"] = String(task.acceptanceCriteria.count)
                AppLogger.audit(.taskCreated, category: "UI", taskID: task.id, fields: auditFields, fieldMaxLength: 240)
                try promoteDraft(to: task)

                // Reset state
                messageText = ""
                messages = []
                extractedSpec = nil
                showSpecCard = false
                pendingPlan = nil
                isApprovedPlanHistoryExpanded = false
                attachedFiles = []
                chainedGoal = ""
                isPlanMode = false
                resetWorktreeTaskChoice()

                onTaskCreated?(task)
            }
        }
    }

    // MARK: - Slash Menu

    private var slashMenuHeight: CGFloat {
        SlashCommandMenuPresentation.menuHeight(rowCount: slashOptions.count)
    }

    /// With content below it the composer is near the top, without room above.
    private var slashMenuOpensDown: Bool { isIdle && idleLayout.below != nil }

    private var slashMenuView: some View {
        ChatPanelSlashCommandMenu(
            options: slashOptions,
            selectedIndex: $slashSelectedIndex,
            onSelect: selectSlashOption
        )
    }

    private func selectSlashOption(_ option: ChatPanelSlashOption) {
        messageText = ChatPanelSlashCommandRouting.selectionText(for: option)
        if option.executesImmediately {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                sendMessage()
            }
        } else {
            isComposerFocused = true
        }
    }

    private func pursueSuggestedNextStep(_ suggestion: String) {
        let trimmed = suggestion.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        messageText = trimmed
        isComposerFocused = true
    }

    // MARK: - Helpers

    private func fileChip(_ file: String) -> some View {
        HStack(spacing: 4) {
            Image(systemName: Formatters.fileIcon(for: file))
                .font(Stanford.ui(11))
                .foregroundStyle(Stanford.lagunita)
            Text(ComposerAttachments.displayName(for: file))
                .font(Stanford.caption(12))
                .foregroundStyle(Stanford.black)
                .lineLimit(1)
            Button {
                attachedFiles.removeAll { $0 == file }
            } label: {
                Image(systemName: "xmark")
                    .font(Stanford.ui(10, weight: .bold))
                    .foregroundStyle(Stanford.coolGrey)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(Stanford.fog)
        .clipShape(Capsule())
        .overlay(Capsule().stroke(Stanford.borderSubtle, lineWidth: 1))
    }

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

    private func attachFile() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = true
        panel.message = "Select files to attach as context"
        if panel.runModal() == .OK {
            for url in panel.urls {
                if !attachedFiles.contains(url.path) {
                    attachedFiles.append(url.path)
                }
            }
        }
    }

    private func loadSSHConnections() {
        guard let ws = workspace, !ws.primaryPath.isEmpty else {
            sshConnections = []
            return
        }
        sshConnections = SSHConnectionManager.load(workspacePath: ws.primaryPath)
    }

    // MARK: - Slash Context (provider-assisted resource creation)

    private func buildSlashContext(for command: String) -> String? {
        guard let ws = workspace else { return nil }

        switch command {
        case "/skill":
            let existingSkills = (ws.skills.map { $0.name }).joined(separator: ", ")
            return """
            The user wants to create a new Skill for their workspace. A Skill defines what tools an AI agent can use \
            and how it should behave. Have a natural conversation to understand what they need.

            Ask about:
            - What the skill should be called
            - What behavior/instructions the agent should follow
            - Which tools should be allowed (available: Read, Write, Edit, Bash, Glob, Grep, WebFetch, WebSearch, Agent, NotebookEdit)
            - Which tools should be blocked (if any)

            Existing skills in this workspace: \(existingSkills.isEmpty ? "none" : existingSkills)

            When you have enough information, output a JSON block to create it:
            ```json
            {"action": "create_skill", "name": "...", "behavior": "...", "allowed": ["Read", "Glob", ...], "blocked": [...]}
            ```
            """

        case "/tool":
            let existingTools = (ws.localTools.map { $0.name }).joined(separator: ", ")
            return """
            The user wants to create a new Tool for their workspace. Tools are local CLI commands, script files, or MCP integrations \
            that agents can use. Have a natural conversation to understand what they need.

            Ask about:
            - What the tool should be called
            - What type: "cli" (command like jq, curl, docker), "script" (path to a script file), or "mcp" (MCP tool name)
            - The command/path/MCP name
            - A brief description of what it does

            Existing tools in this workspace: \(existingTools.isEmpty ? "none" : existingTools)

            When you have enough information, output a JSON block to create it:
            ```json
            {"action": "create_tool", "name": "...", "type": "cli|script|mcp", "command": "...", "description": "..."}
            ```
            """

        case "/connector":
            let existingConnectors = (ConnectionSwitch.onAccounts(in: ws).map { "\($0.name) (\($0.serviceType))" }).joined(separator: ", ")
            return """
            The user wants to create a new Connector for their workspace. Connectors provide authentication and configuration \
            for external services like Jira, GitHub, Slack, databases, REST APIs, etc. Have a natural conversation to understand what they need.

            Ask about:
            - What the connector should be called
            - What service type (jira, github, slack, database, rest_api, confluence, or custom)
            - The base URL for the service
            - Authentication method (none, basic, bearer, api_key)
            - Credential key/value pairs they need (e.g. JIRA_EMAIL, JIRA_API_TOKEN, GITHUB_TOKEN, etc.)

            Existing connectors: \(existingConnectors.isEmpty ? "none" : existingConnectors)

            When you have enough information, output a JSON block to create it:
            ```json
            {"action": "create_connector", "name": "...", "serviceType": "jira", "baseURL": "https://...", "authMethod": "bearer", "credentials": {"KEY": "value", ...}}
            ```
            """

        case "/template":
            let templates = ws.templates
            if templates.isEmpty { return nil }
            let templateList = templates.enumerated().map { (i, t) in
                "- **\(t.name)**: \(t.templateDescription.isEmpty ? t.mainGoal.prefix(80) : Substring(t.templateDescription))"
            }.joined(separator: "\n")
            let templateIDs = templates.map { $0.id.uuidString }.joined(separator: ", ")
            return """
            The user wants to create a task from a template. Available templates:
            \(templateList)

            Template IDs (in same order): \(templateIDs)

            Have a natural conversation. Ask which template they want to use, what to call the task, and collect values \
            for any template variables. When ready, output a JSON block:
            ```json
            {"action": "use_template", "templateID": "uuid-string", "taskTitle": "...", "variables": {"var_name": "value", ...}}
            ```
            """

        case "/routine", "/schedule":
            let existingSchedules = (ws.schedules.map { "\($0.name) (\($0.frequencySummary))" }).joined(separator: ", ")
            let skillList = availableSkills.map { $0.name }.joined(separator: ", ")
            return """
            The user wants to create a new Routine for their workspace. A Routine runs work automatically on a \
            recurring basis (daily, weekly, at intervals, or once). Have a natural conversation to understand what they need.

            Ask about:
            - What the routine should be called (a short name)
            - A short description, if useful
            - What the agent should do each time it runs (detailed instructions)
            - Any folders the routine should use as context
            - How often it should run: "once", "interval" (e.g. every 2 hours), "daily" (at a specific time), or "weekly" (on a specific day and time)
            - For interval: how many seconds between runs (900=15m, 1800=30m, 3600=1h, 14400=4h, 43200=12h)
            - For daily/weekly: what hour (0-23) and minute (0, 15, 30, 45)
            - For weekly: what day (1=Sunday, 2=Monday, 3=Tuesday, 4=Wednesday, 5=Thursday, 6=Friday, 7=Saturday)

            Existing routines: \(existingSchedules.isEmpty ? "none" : existingSchedules)
            Available capabilities to attach: \(skillList.isEmpty ? "none" : skillList)

            When you have enough information, output a JSON block to create it:
            ```json
            {"action": "create_schedule", "name": "...", "description": "...", "instructions": "...", "scheduleType": "daily", "intervalSeconds": 3600, "dailyHour": 9, "dailyMinute": 0, "weeklyDayOfWeek": 2, "routinePaths": ["/absolute/folder"], "skills": ["skill name", ...]}
            ```
            Only include the fields relevant to the chosen scheduleType. routinePaths and skills are optional.
            """

        default:
            return nil
        }
    }

    /// Instructions for /recap — one-shot prose summary so the user can pause and resume later.
    /// No JSON action; the provider's markdown response is shown directly in the chat.
    private func buildRecapContext() -> String {
        return """
        The user typed /recap. They are the sole reader and will use this to resume their own work after a context switch.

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
        """
    }

    /// Parse provider responses for JSON action blocks and execute them
    private func handleSlashAction(in response: String) {
        guard activeSlashContext != nil else { return }

        // Look for ```json ... ``` blocks
        guard let regex = Self.jsonBlockRegex,
              let match = regex.firstMatch(in: response, range: NSRange(response.startIndex..., in: response)),
              let jsonRange = Range(match.range(at: 1), in: response) else {
            return
        }

        let jsonStr = String(response[jsonRange])
        guard let data = jsonStr.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let action = json["action"] as? String else {
            return
        }

        guard let ws = workspace else { return }

        switch action {
        case "create_skill":
            let name = json["name"] as? String ?? "New Skill"
            let behavior = json["behavior"] as? String ?? ""
            let allowed = json["allowed"] as? [String] ?? Skill.defaultAllowed

            let skill = WorkspaceCommandService.createSkill(
                name: name,
                behaviorInstructions: behavior,
                allowedTools: allowed,
                disallowedTools: [],
                workspace: ws,
                modelContext: modelContext,
                source: "conversation"
            )
            activeSlashContext = nil
            messages.append(ChatMessage(role: "assistant", content: "Skill **\(name)** created with \(skill.allowedTools.count) allowed tools.\n\nYou can customize it in **Configure > Skills**."))

        case "create_tool":
            let name = json["name"] as? String ?? "New Tool"
            let toolType = json["type"] as? String ?? "cli"
            let command = json["command"] as? String ?? ""
            let desc = json["description"] as? String ?? ""

            WorkspaceCommandService.createTool(
                name: name,
                toolType: toolType,
                command: command,
                description: desc,
                workspace: ws,
                modelContext: modelContext,
                source: "conversation"
            )
            activeSlashContext = nil
            let typeLabel = toolType == "cli" ? "CLI Command" : toolType == "script" ? "Script File" : "MCP Tool"
            messages.append(ChatMessage(role: "assistant", content: "Tool **\(name)** (\(typeLabel)) created.\nCommand: `\(command)`\n\nYou can edit it in **Configure > Tools**."))

        case "create_connector":
            let name = json["name"] as? String ?? "New Connector"
            let serviceType = json["serviceType"] as? String ?? "custom"
            let baseURL = json["baseURL"] as? String ?? ""
            let authMethod = json["authMethod"] as? String ?? "none"
            let credentials = json["credentials"] as? [String: String] ?? [:]

            let (_, failedCredentialKeys, credentialRejections) = WorkspaceCommandService.createConnector(
                name: name,
                serviceType: serviceType,
                baseURL: baseURL,
                authMethod: authMethod,
                credentials: credentials,
                workspace: ws,
                modelContext: modelContext,
                allowCredentialUserInteraction: !credentials.isEmpty,
                source: "conversation"
            )
            activeSlashContext = nil
            if failedCredentialKeys.isEmpty {
                messages.append(ChatMessage(role: "assistant", content: "Connector **\(name)** (\(serviceType.replacingOccurrences(of: "_", with: " ").capitalized)) created.\nBase URL: `\(baseURL)`\nCredentials: \(credentials.count) keys stored in Keychain.\n\nYou can edit it in **Configure > Connectors**."))
            } else {
                messages.append(ChatMessage(role: "assistant", content: "Connector **\(name)** created, but \(failedCredentialKeys.count) of \(credentials.count) credential(s) were not stored: \(failedCredentialKeys.joined(separator: ", ")).\n\n\(credentialRejections.isEmpty ? "Add them again in **Configure > Connectors**." : credentialRejections.joined(separator: "\n"))"))
            }

        case "use_template":
            guard let templateIDStr = json["templateID"] as? String,
                  let templateUUID = UUID(uuidString: templateIDStr),
                  let tmpl = ws.templates.first(where: { $0.id == templateUUID }) else {
                return
            }

            let taskTitle = json["taskTitle"] as? String ?? tmpl.name
            let variables = json["variables"] as? [String: String] ?? [:]
            do { try WorkspaceCommandService.requireTemplateWork(consultation: isConsultationMode) }
            catch { reportTaskCreationError(error); return }

            performTaskCreation {
                try WorkspaceCommandService.requireTemplateWork(consultation: isConsultationMode)
                let checkoutSource = try await templateCheckoutSource(branchTitle: taskTitle)
                let creation = try WorkspaceCommandService.createTemplateTasks(
                    template: tmpl,
                    taskTitle: taskTitle,
                    variables: variables,
                    selectedSkills: selectedSkills,
                    defaultModel: normalizedDefaultModel,
                    defaultRuntimeID: defaultRuntime.rawValue,
                    workspace: ws,
                    modelContext: modelContext,
                    source: "template",
                    consultation: isConsultationMode,
                    checkoutSource: checkoutSource
                )
                activeSlashContext = nil
                if creation.checkoutUnavailable {
                    messages.append(ChatMessage(role: "assistant", content: "ASTRA is removing this conversation's worktree, so the template task wasn't created. Try again in a moment."))
                    return
                }
                if !creation.initialRequestSubmitted { messages.append(ChatMessage(role: "assistant", content: "The template task was saved as a draft because ASTRA could not queue its initial run. Open the task and retry when ready.")) }
                onTaskCreated?(creation.mainTask)
            }

        case "create_schedule":
            let name = json["name"] as? String ?? "New Routine"
            let goal = (json["instructions"] as? String) ?? (json["goal"] as? String) ?? ""
            let description = json["description"] as? String ?? ""
            let scheduleTypeRaw = json["scheduleType"] as? String ?? "daily"
            let scheduleType = ScheduleType(rawValue: scheduleTypeRaw) ?? .daily

            let runtime = defaultRuntime
            let model = normalizedDefaultModel
            let schedule = TaskSchedule(name: name, goal: goal, workspace: ws, runtimeID: runtime.rawValue, scheduleType: scheduleType)
            schedule.routineDescription = description

            // Configure based on type
            if let interval = json["intervalSeconds"] as? Int {
                schedule.intervalSeconds = interval
            }
            if let hour = json["dailyHour"] as? Int {
                schedule.dailyHour = hour
            }
            if let minute = json["dailyMinute"] as? Int {
                schedule.dailyMinute = minute
            }
            if let dow = json["weeklyDayOfWeek"] as? Int {
                schedule.weeklyDayOfWeek = dow
            }
            if let paths = json["routinePaths"] as? [String] {
                schedule.routinePaths = paths
            }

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
                let matchedIDs = ws.skills.filter { skillNames.contains($0.name) }.map { $0.id.uuidString }
                schedule.skillIDs = matchedIDs
            }

            schedule.model = model
            schedule.reasoningEffort = composerReasoningEffort(model: model, runtime: runtime)
            schedule.tokenBudget = defaultBudget

            modelContext.insert(schedule)
            WorkspacePersistenceCoordinator.saveAndAutoExport(workspace: ws, modelContext: modelContext)
            activeSlashContext = nil

            messages.append(ChatMessage(role: "assistant", content: "Routine **\(name)** created.\nFrequency: \(schedule.frequencySummary)\nInstructions: \(goal.prefix(120))...\n\nThe routine is enabled and will run automatically. You can manage it in the **Routines** section of the sidebar."))
            AppLogger.audit(.taskStats, category: "UI", fields: [
                "event": "schedule_created",
                "source": "conversation",
                "workspace_id": ws.id.uuidString,
                "schedule_type": scheduleTypeRaw
            ])

        default:
            break
        }
    }

    // MARK: - Draft Management

    @discardableResult
    func saveDraft() async throws -> AgentTask? {
        guard !messages.isEmpty else { return composerDraft }

        let draftMessages = messages.map { DraftChatMessagePayload(role: $0.role, content: $0.content) }
        let json = String(decoding: try JSONEncoder().encode(draftMessages), as: UTF8.self)

        if let draft = composerDraft {
            let workerSelection = composerWorkerSelection
            let runtime = workerSelection.profile.runtime
            let model = workerSelection.profile.model
            // Update existing draft
            draft.draftMessages = json
            draft.title = String(messages.first?.content.prefix(60) ?? "Draft")
            draft.goal = messages.first?.content ?? draft.goal
            draft.tokenBudget = workerSelection.profile.tokenBudget
            draft.model = model
            draft.runtimeID = runtime.rawValue
            draft.reasoningEffort = composerReasoningEffort(model: model, runtime: runtime)
            draft.runtimeExplicitlySelected = TaskComposerCoordinator.explicitRuntimeSelection(
                existing: draft.runtimeExplicitlySelected,
                composerFlagged: composerRuntimeExplicitlySelected
            )
            draft.inputs = ComposerAttachments.inputs(draft.inputs, replacingPathsWith: attachedFiles)
            draft.skills = AgentTask.storableSkills(scopedSelectedSkills(forTaskText: draft.goal, inputs: attachedFiles), in: draft.workspace)
            TaskCapabilitySnapshotter.capture(for: draft)
            draft.useAgentTeam = useAgentTeam
            draft.teamSize = teamSize
            NewTaskWorktreeComposerFlow.saveChoice(&worktreeSelection, on: draft, modelContext: modelContext)
            if draftToLoad == nil {
                NewTaskWorktreeComposerFlow.followWorkspaceDefault(draft)
            }
            if TaskPolicyStore.latestSelectedLevel(for: draft) != currentAgentPolicyLevel {
                recordPolicySelection(on: draft, level: currentAgentPolicyLevel, source: "draft_updated")
            }
            TaskRoleProfileStore.recordSelected(workerSelection, task: draft, modelContext: modelContext)
            draft.updatedAt = Date()
            try WorkspacePersistenceCoordinator.saveAndAutoExportOrThrow(workspace: draft.workspace, modelContext: modelContext)
            return draft
        } else {
            // Gate creation at the source: don't persist a brand-new draft for a
            // throwaway greeting/probe chat ("hi", "who are you"). Once the thread
            // carries real intent — a second user turn, plan mode, or a candidate
            // plan — it persists normally and captures the full conversation. This
            // keeps the long tail of "open chat, type hi, wander off" out of the
            // store entirely, complementing the board filter and launch prune.
            if !isPlanMode, pendingPlan == nil {
                let userMessages = messages.filter { $0.role == "user" }.map(\.content)
                if TaskConversationSignal.isLowSignalConversation(
                    goal: messages.first?.content ?? "",
                    userMessages: userMessages
                ) {
                    return nil
                }
            }
            let workerSelection = composerWorkerSelection
            let runtime = workerSelection.profile.runtime
            let model = workerSelection.profile.model
            // Create new draft
            let title = String(messages.first?.content.prefix(60) ?? "Draft")
            let draft = AgentTask(
                title: title,
                goal: messages.first?.content ?? "",
                workspace: workspace,
                tokenBudget: workerSelection.profile.tokenBudget,
                model: model,
                runtime: runtime
            )
            draft.runtimeExplicitlySelected = composerRuntimeExplicitlySelected
            draft.reasoningEffort = composerReasoningEffort(model: model, runtime: runtime)
            draft.draftMessages = json
            draft.inputs = attachedFiles
            TaskWorkspaceConsultationPolicy.apply(isConsultationMode, to: draft)
            draft.skills = AgentTask.storableSkills(scopedSelectedSkills(forTaskText: draft.goal, inputs: attachedFiles), in: draft.workspace)
            TaskCapabilitySnapshotter.capture(for: draft)
            draft.useAgentTeam = useAgentTeam
            draft.teamSize = teamSize
            modelContext.insert(draft)
            TaskRoleProfileStore.recordSelected(workerSelection, task: draft, modelContext: modelContext)
            recordPolicySelection(on: draft, level: currentAgentPolicyLevel, source: "draft_created")
            NewTaskWorktreeComposerFlow.saveChoice(&worktreeSelection, on: draft, modelContext: modelContext)
            NewTaskWorktreeComposerFlow.followWorkspaceDefault(draft)
            draftTask = draft
            try WorkspacePersistenceCoordinator.saveAndAutoExportOrThrow(workspace: draft.workspace, modelContext: modelContext)
            return draft
        }
    }

    private func initializeComposerPolicyFromDefaults() {
        if let draftToLoad, draftToLoad.isLive,
           let selected = TaskPolicyStore.latestSelectedLevel(for: draftToLoad) {
            composerPolicyLevelRaw = selected.rawValue
            composerSkipPermissions = selected == .autonomous
            return
        }
        let roleLevel = workerRoleSelection.profile.policyLevel
        let level = globalSkipPermissions ? .autonomous : roleLevel
        composerPolicyLevelRaw = level.rawValue
        composerSkipPermissions = level == .autonomous
    }

    private func recordPolicySelection(on task: AgentTask, source: String) {
        recordPolicySelection(on: task, level: currentAgentPolicyLevel, source: source)
    }

    private func recordPolicySelectionIfChanged(on task: AgentTask, source: String) {
        guard TaskPolicyStore.latestSelectedLevel(for: task) != currentAgentPolicyLevel else { return }
        recordPolicySelection(on: task, source: source)
    }

    private func recordPolicySelection(on task: AgentTask, level: AgentPolicyLevel, source: String) {
        TaskPolicyStore.recordSelection(
            level: level,
            task: task,
            modelContext: modelContext,
            source: source
        )
    }

    private func preparePendingPlan(from response: String, fallbackGoal: String, on task: AgentTask, allowFallback: Bool = false) {
        if let structuredPlan = TaskPlanService.parsePlanPayload(from: response) {
            pendingPlan = structuredPlan
        } else if allowFallback {
            pendingPlan = TaskPlanService.parsePlan(from: response, fallbackGoal: fallbackGoal)
        }
        task.updatedAt = Date()
        WorkspacePersistenceCoordinator.saveAndAutoExport(workspace: task.workspace, modelContext: modelContext)
    }

    private func recordPlanConversationEvents(on task: AgentTask) {
        let existingCount = task.events.filter {
            $0.type == TaskPlanConversationEventTypes.userMessage ||
                $0.type == TaskPlanConversationEventTypes.assistantMessage
        }.count
        guard existingCount < messages.count else { return }

        for message in messages.dropFirst(existingCount) {
            let type = message.role == "user"
                ? TaskPlanConversationEventTypes.userMessage
                : TaskPlanConversationEventTypes.assistantMessage
            modelContext.insert(TaskEvent(task: task, type: type, payload: message.content))
        }
    }

    private func newTaskPlanInstructions() -> String {
        """
        GOAL MODE:
        You are helping the user move from exploration to an approved executable goal and plan. Do not execute tools, shell commands, writes, or external mutations.
        The visible primary action is "Define Goal" while exploring. The user's confirmation button is named "Approve Plan" once a candidate goal exists. Do not tell the user to click "Create Task" in Goal Mode; when the draft is acceptable, tell them to click "Approve Plan".

        When you can propose a useful starting plan, include exactly one structured plan line before any prose or clarification questions, using this prefix:
        ASTRA_PLAN {"version":1,"planID":"UUID","title":"Short title","goal":"Brief goal summary","steps":[{"id":"stable-step-id","title":"Step title","detail":"What to do","status":"pending","risk":"low","likelyTools":["Read"],"doneSignal":"How ASTRA knows this step is done","outputs":[{"kind":"file","scope":"task_output","path":"relative/path.ext","required":true,"prepareParentDirectories":true}]}],"validationContract":{"version":1,"assertions":[{"id":"artifact-exists","scope":"plan","description":"Generated artifact exists","method":"artifact","required":true,"path":"relative/path.ext"},{"id":"artifact-text","scope":"plan","description":"Generated artifact contains expected text","method":"text_contains","required":true,"path":"relative/path.ext","evidenceQuery":"Expected visible text"}]}}

        Step risk must be low, medium, or high. Step status must be pending. Include every likely permission needed for each step: Read for inspection, Grep for search, Write for creating files, Edit for changing existing files, and Bash for tests/builds/scripts. If a step creates an HTML/CSS/JS/file artifact, include Write in likelyTools and add an outputs entry with kind file, scope task_output, and the relative path. Use task_output for generated task artifacts; use workspace only when the user explicitly asks to modify the project/repository. Include a done signal for each step. Include validationContract assertions when the task has verifiable proof, such as commands that must exit 0, artifacts that must exist, file text that must be present, manual approvals, structured text evidence, browser-visible behavior in a generated artifact, or independent verifier review. Use method values command, artifact, text_contains, manual, text_evidence, browser_behavior, or verifier. For generated files, prefer artifact plus text_contains assertions instead of shell commands; set path to the generated artifact path and evidenceQuery to the expected text. For browser_behavior, set path to the generated HTML/artifact path and evidenceQuery to the expected visible text. Command assertions must be a single allowlisted command and must not use shell composition such as &&, ||, semicolons, pipes, or redirects. Use scope plan for final proof and scope step with stepID for step-specific proof. After the ASTRA_PLAN line, keep prose brief: summarize assumptions and ask only the most important clarification questions before approval. Ask only clarifying questions, without ASTRA_PLAN, if there is not enough information to define a responsible goal.
        """
    }

    private var isConsultationMode: Bool {
        TaskWorkspaceConsultationPolicy.composerSelection(for: composerDraft, newTaskSelection: newTaskConsultationMode)
    }

    private var consultationModeBinding: Binding<Bool> {
        Binding(get: { isConsultationMode }, set: { enabled in
            submissionIntent.cancel()
            if let draft = composerDraft {
                TaskWorkspaceConsultationPolicy.select(enabled, for: draft, in: modelContext)
            } else {
                newTaskConsultationMode = enabled
            }
        })
    }

    private func loadDraftMessages(_ task: AgentTask) {
        // Adopt this draft's own persisted runtime pick and chips, not whatever this view held before.
        composerRuntimeExplicitlySelected = task.runtimeExplicitlySelected
        attachedFiles = ComposerAttachments.paths(in: task.inputs)
        NewTaskWorktreeComposerFlow.restoreChoice(&worktreeSelection, from: task)
        // First try loading from draftMessages JSON
        if !task.draftMessages.isEmpty,
           let data = task.draftMessages.data(using: .utf8),
           let decoded = try? JSONDecoder().decode([DraftChatMessagePayload].self, from: data) {
            messages = decoded.map { ChatMessage(role: $0.role, content: $0.content) }
            draftTask = task
            isPlanMode = !isConsultationMode
            return
        }

        // Fallback: reconstruct conversation from task events (e.g. task moved back to draft from queued)
        let events = task.events.sorted { $0.timestamp < $1.timestamp }
        var restored: [ChatMessage] = []
        for event in events {
            switch event.type {
            case "user.message":
                restored.append(ChatMessage(role: "user", content: event.payload))
            case "agent.response":
                restored.append(ChatMessage(role: "assistant", content: event.payload))
            default:
                break
            }
        }
        draftTask = task
        if !restored.isEmpty {
            messages = restored
            isPlanMode = !isConsultationMode
        }
    }

    /// Save current chat messages as TaskEvent records on the task
    private func saveConversationAsEvents(on task: AgentTask) {
        for msg in messages {
            let eventType = msg.role == "user" ? "user.message" : "agent.response"
            let event = TaskEvent(task: task, type: eventType, payload: msg.content)
            modelContext.insert(event)
        }
    }

    /// The real task replaces the draft; worktrees it didn't take over are
    /// given back. Throws, leaving the composer as it is, while the draft's
    /// deletion isn't saved.
    private func promoteDraft(to finalTask: AgentTask) throws {
        if let draft = draftTask, draft !== finalTask {
            try NewTaskWorktreeComposerFlow.promote(draft, to: finalTask, modelContext: modelContext, resourceQueue: taskQueue)
            draftTask = nil
        }
        // finalTask already captured the flag; reset it so a later, unrelated
        // task in this same view instance isn't mismarked as explicit.
        composerRuntimeExplicitlySelected = false
    }

}

// MARK: - Plan Review Cards

private struct ApprovedPlanReadyCard: View {
    let plan: TaskPlanPayload
    @Binding var isHistoryExpanded: Bool
    let isPlanCanvasVisible: Bool
    let onOpenPlan: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "checkmark.circle.fill")
                    .font(Stanford.ui(22, weight: .semibold))
                    .foregroundStyle(Stanford.paloAltoGreen)
                    .frame(width: 28)

                VStack(alignment: .leading, spacing: 5) {
                    Text("Plan ready")
                        .font(Stanford.heading(20))
                    Text("The approved plan can still be refined on the Shelf before running it.")
                        .font(Stanford.caption(14))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: 0)
            }

            VStack(alignment: .leading, spacing: 6) {
                Text(plan.title)
                    .font(Stanford.body(16).weight(.semibold))
                Text("\(plan.steps.count) planned \(plan.steps.count == 1 ? "step" : "steps")")
                    .font(Stanford.caption(13))
                    .foregroundStyle(.secondary)
            }
            .padding(.leading, 40)

            HStack(spacing: 10) {
                Button {
                    onOpenPlan()
                } label: {
                    Label(
                        isPlanCanvasVisible ? "Hide Plan" : "Open Plan",
                        systemImage: "list.bullet.clipboard"
                    )
                        .labelStyle(.titleAndIcon)
                }
                .buttonStyle(StanfordButtonStyle(isPrimary: false))
                .controlSize(.small)
                .help(isPlanCanvasVisible ? "Hide plan shelf" : "Open plan shelf")

                Button {
                    withAnimation(.snappy(duration: 0.18)) {
                        isHistoryExpanded.toggle()
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: isHistoryExpanded ? "chevron.up" : "chevron.down")
                            .font(Stanford.ui(11, weight: .semibold))
                        Text(isHistoryExpanded ? "Hide planning discussion" : "Show planning discussion")
                            .font(Stanford.caption(13).weight(.semibold))
                    }
                    .foregroundStyle(Stanford.lagunita)
                }
                .buttonStyle(.plain)

                Spacer(minLength: 0)
            }
            .padding(.leading, 40)
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Stanford.fog)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(Stanford.lagunita.opacity(Stanford.strokeActive), lineWidth: 1)
        )
    }
}

private struct DraftPlanPreviewCard: View {
    let plan: TaskPlanPayload
    @State private var isCollapsed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "list.bullet.clipboard")
                    .font(Stanford.ui(20, weight: .semibold))
                    .foregroundStyle(Stanford.lagunita)
                    .frame(width: 26)

                VStack(alignment: .leading, spacing: 4) {
                    Text("Draft plan")
                        .font(Stanford.heading(19))
                    Text("Review the proposed steps. Use the action bar below to approve, regenerate, or keep discussing.")
                        .font(Stanford.caption(13))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: 0)

                Button {
                    withAnimation(.snappy(duration: 0.18)) {
                        isCollapsed.toggle()
                    }
                } label: {
                    HStack(spacing: 5) {
                        Text(isCollapsed ? "Show" : "Hide")
                        Image(systemName: isCollapsed ? "chevron.down" : "chevron.up")
                    }
                    .font(Stanford.caption(13).weight(.semibold))
                    .foregroundStyle(Stanford.lagunita)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 6)
                    .background(Stanford.lagunita.opacity(0.08))
                    .clipShape(Capsule())
                }
                .buttonStyle(.plain)
                .help(isCollapsed ? "Show draft plan" : "Hide draft plan")
            }

            if isCollapsed {
                Text("\(plan.steps.count) planned \(plan.steps.count == 1 ? "step" : "steps") hidden")
                    .font(Stanford.caption(13))
                    .foregroundStyle(.secondary)
                    .padding(.leading, 36)
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    Text(plan.title)
                        .font(Stanford.body(16).weight(.semibold))
                    Text(plan.goal)
                        .font(Stanford.caption(14))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                VStack(alignment: .leading, spacing: 12) {
                    ForEach(Array(plan.steps.prefix(5).enumerated()), id: \.element.id) { index, step in
                        HStack(alignment: .top, spacing: 10) {
                            Text("\(index + 1).")
                                .font(Stanford.caption(13).weight(.semibold))
                                .foregroundStyle(Stanford.lagunita)
                                .frame(width: 22, alignment: .trailing)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(step.title)
                                    .font(Stanford.caption(14).weight(.semibold))
                                if !step.detail.isEmpty {
                                    Text(step.detail)
                                        .font(Stanford.caption(13))
                                        .foregroundStyle(.secondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                        }
                    }
                    if plan.steps.count > 5 {
                        Text("+ \(plan.steps.count - 5) more steps")
                            .font(Stanford.caption(13))
                            .foregroundStyle(.secondary)
                            .padding(.leading, 32)
                    }
                }
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Stanford.fog)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(Stanford.lagunita.opacity(Stanford.strokeActive), lineWidth: 1)
        )
    }
}
