import AppKit
import SwiftUI
import ASTRACore
import ASTRAModels

struct SettingsRuntimeTab: View {
    @Environment(\.preflightCache) private var preflightCache

    @Binding var defaultModel: String
    @Binding var defaultTokenBudget: Int
    @Binding var defaultAgentPolicyLevelRaw: String
    @Binding var defaultRuntimeID: String
    @Binding var claudePath: String
    @Binding var copilotPath: String
    @Binding var runtimeProviderSettingsRevision: Int
    @Binding var claudeAvailableModels: String
    @Binding var copilotAvailableModels: String
    @Binding var runtimeModelCacheRevision: Int
    @Binding var validationModel: String

    @AppStorage(AppStorageKeys.budgetEnforcementMode) private var budgetEnforcementModeRaw =
        TaskExecutionDefaults.budgetEnforcementMode.rawValue
    @AppStorage(AppStorageKeys.sandboxEnforcement) private var sandboxEnforcementRaw =
        ExecutionSandboxSettings.defaultEnforcement.rawValue
    @AppStorage(AppStorageKeys.sandboxReadScope) private var sandboxReadScopeRaw =
        ExecutionSandboxSettings.defaultReadScope.rawValue
    @AppStorage(AppStorageKeys.sandboxAllowNetwork) private var sandboxAllowNetwork =
        ExecutionSandboxSettings.defaultAllowNetwork
    @AppStorage(AppStorageKeys.sandboxLayerNativeProviders) private var sandboxLayerNativeProviders =
        ExecutionSandboxSettings.defaultLayerNativeProviders
    @AppStorage(AppStorageKeys.defaultReasoningEffort) private var defaultReasoningEffortRaw = ""
    @AppStorage(AppStorageKeys.claudeProvider) private var claudeProviderRaw = ClaudeProvider.anthropic.rawValue
    @AppStorage(AppStorageKeys.antigravityAuthMode) private var antigravityAuthModeRaw = AntigravityAuthMode.consumer.rawValue
    @AppStorage(AppStorageKeys.claudeVertexProjectID) private var claudeVertexProjectID = ""
    @AppStorage(AppStorageKeys.claudeVertexRegion) private var claudeVertexRegion = ""
    @AppStorage(AppStorageKeys.claudeVertexOpusModel) private var claudeVertexOpusModel = ""
    @AppStorage(AppStorageKeys.claudeVertexSonnetModel) private var claudeVertexSonnetModel = ""
    @AppStorage(AppStorageKeys.claudeVertexHaikuModel) private var claudeVertexHaikuModel = ""
    @StateObject private var settingsRuntimeSetup = RuntimeSetupModel()
    @StateObject private var antigravityADCSetup = AntigravityADCSetupModel()
    @State private var detectedPath = ""
    @State private var detectedCopilotPath = ""
    @State private var providerPathDrafts: [AgentRuntimeID: String] = [:]
    @State private var detectedProviderPaths: [AgentRuntimeID: String] = [:]

    private let budgetPresets = TaskExecutionDefaults.budgetPresets

    init(
        defaultModel: Binding<String>,
        defaultTokenBudget: Binding<Int>,
        defaultAgentPolicyLevelRaw: Binding<String>,
        defaultRuntimeID: Binding<String>,
        claudePath: Binding<String>,
        copilotPath: Binding<String>,
        runtimeProviderSettingsRevision: Binding<Int>,
        claudeAvailableModels: Binding<String>,
        copilotAvailableModels: Binding<String>,
        runtimeModelCacheRevision: Binding<Int>,
        validationModel: Binding<String>
    ) {
        self._defaultModel = defaultModel
        self._defaultTokenBudget = defaultTokenBudget
        self._defaultAgentPolicyLevelRaw = defaultAgentPolicyLevelRaw
        self._defaultRuntimeID = defaultRuntimeID
        self._claudePath = claudePath
        self._copilotPath = copilotPath
        self._runtimeProviderSettingsRevision = runtimeProviderSettingsRevision
        self._claudeAvailableModels = claudeAvailableModels
        self._copilotAvailableModels = copilotAvailableModels
        self._runtimeModelCacheRevision = runtimeModelCacheRevision
        self._validationModel = validationModel
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                settingsRuntimeHeader

                RuntimeSetupSection(model: settingsRuntimeSetup, onSwitchAntigravityToADC: { antigravityAuthModeRaw = AntigravityAuthMode.adc.rawValue })

                advancedProviderSettingsCard

                runtimeGuardrailsCard
            }
            .padding(.horizontal, 28)
            .padding(.vertical, 24)
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
        .task {
            await startRuntimeSetup()
        }
        .onChange(of: settingsRuntimeSetup.selectedRuntime) {
            syncSelectedRuntime()
        }
        .onChange(of: settingsRuntimeSetup.readinessReport) {
            Task { await refreshModelAvailabilityIfReady() }
        }
        .onChange(of: runtimeProviderSettingsRevision) {
            loadProviderPathDrafts()
        }
        .onChange(of: claudeAvailableModels) {
            alignDefaultModelsWithRuntime()
        }
        .onChange(of: copilotAvailableModels) {
            alignDefaultModelsWithRuntime()
        }
        .onChange(of: runtimeModelCacheRevision) {
            alignDefaultModelsWithRuntime()
        }
    }

    private var settingsRuntimeHeader: some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: "terminal.fill")
                .font(Stanford.ui(22, weight: .semibold))
                .foregroundStyle(Stanford.interactive)
                .frame(width: 44, height: 44)
                .background(Stanford.interactive.opacity(0.12))
                .clipShape(RoundedRectangle(cornerRadius: 12))

            VStack(alignment: .leading, spacing: 4) {
                Text("Choose an AI Runtime")
                    .font(Stanford.pageTitle(22))
                    .foregroundStyle(Stanford.black)
                Text("ASTRA drives a coding-agent CLI on this Mac. Pick the runtime new tasks should use.")
                    .font(Stanford.body(14))
                    .foregroundStyle(Stanford.coolGrey)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var advancedProviderSettingsCard: some View {
        SettingsRuntimeCard(
            title: "Provider Details",
            subtitle: "Optional overrides for the selected runtime."
        ) {
            let runtime = settingsRuntimeSetup.selectedRuntime

            VStack(alignment: .leading, spacing: 12) {
                providerPathRow(
                    title: "\(runtime.displayName) path",
                    path: providerPathBinding(for: runtime),
                    prompt: "Auto-detected",
                    detectedPath: detectedProviderPath(for: runtime),
                    detectAction: { detectCLI(for: runtime) },
                    saveAction: runtime == .claudeCode || runtime == .copilotCLI
                        ? nil
                        : { saveProviderPathDraft(for: runtime) },
                    hasUnsavedChanges: hasUnsavedProviderPathDraft(for: runtime)
                )

                if runtime == .claudeCode {
                    claudeRouteSettings
                } else {
                    let descriptor = AgentRuntimeAdapterRegistry.descriptor(for: runtime)
                    if !descriptor.authHint.isEmpty {
                        Text(descriptor.authHint)
                            .font(Stanford.caption(12))
                            .foregroundStyle(Stanford.coolGrey)
                            .textSelection(.enabled)
                    }
                    if runtime == .antigravityCLI {
                        settingsDivider
                        antigravityRouteSettings
                    }
                }
                settingsDivider
                SensitiveDataApprovalRow(runtime: runtime)
                    .id(runtime)
                if runtime == .copilotCLI {
                    settingsDivider
                    Picker("Repository instructions", selection: Binding(
                        get: { RuntimeProviderSettingsStore.copilotRepositoryInstructionMode().rawValue },
                        set: { value in
                            RuntimeProviderSettingsStore.setCopilotRepositoryInstructionMode(CopilotRepositoryInstructionMode(rawValue: value) ?? .guidance)
                            runtimeProviderSettingsRevision = UserDefaults.standard.integer(forKey: AppStorageKeys.runtimeProviderSettingsRevision)
                        }
                    )) {
                        ForEach(CopilotRepositoryInstructionMode.allCases) { mode in
                            Text(mode.label).tag(mode.rawValue)
                        }
                    }
                    Text(RuntimeProviderSettingsStore.copilotRepositoryInstructionMode().explanation)
                        .font(Stanford.caption(12))
                        .foregroundStyle(Stanford.coolGrey)
                        .fixedSize(horizontal: false, vertical: true)
                }
                // Capability-gated, so it stays outside the provider branch
                // above: Claude declares `supportsReasoningEffort` too, and
                // nesting this in the `else` hid the picker from the one
                // runtime whose probe reports the richest effort list.
                if AgentRuntimeAdapterRegistry.descriptor(for: runtime).supportsReasoningEffort {
                    settingsDivider
                    reasoningEffortSettings(for: runtime)
                }
            }
        }
    }

    private var runtimeGuardrailsCard: some View {
        SettingsRuntimeCard(
            title: "Runtime Guardrails",
            subtitle: RuntimeGuardrailsPresentation.hostPrivacyStatus
        ) {
            VStack(alignment: .leading, spacing: 14) {
                runtimeHostPrivacyBoundaryRow

                Text(RuntimeGuardrailsPresentation.hostPrivacyDetail)
                    .font(Stanford.caption(12))
                    .foregroundStyle(Stanford.coolGrey)
                    .fixedSize(horizontal: false, vertical: true)

                settingsDivider

                Picker("Default Budget", selection: $defaultTokenBudget) {
                    ForEach(budgetPresets, id: \.self) { budget in
                        Text(RuntimeBudgetPresentation.settingsLabel(for: budget)).tag(budget)
                    }
                }

                if RuntimeBudgetPresentation.isEnabled(defaultTokenBudget) {
                    Picker("Budget Enforcement", selection: $budgetEnforcementModeRaw) {
                        ForEach(BudgetEnforcementMode.allCases) { mode in
                            Text(mode.label).tag(mode.rawValue)
                        }
                    }
                    .pickerStyle(.segmented)

                    Text(selectedBudgetEnforcementMode.helpText)
                        .font(Stanford.caption(12))
                        .foregroundStyle(Stanford.coolGrey)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Picker("Default Policy", selection: defaultPolicySelectionBinding) {
                    ForEach(AgentPolicyLevel.primaryCases) { level in
                        Label(level.displayName, systemImage: level.symbolName)
                            .tag(level.rawValue)
                    }
                }

                Text(selectedDefaultPolicyLevel.shortDescription)
                    .font(Stanford.caption(12))
                    .foregroundStyle(Stanford.coolGrey)
                    .fixedSize(horizontal: false, vertical: true)

                Picker("Execution Sandbox", selection: sandboxEnforcementSelectionBinding) {
                    ForEach(ExecutionSandboxEnforcement.allCases) { mode in
                        Text(mode.displayName).tag(mode.rawValue)
                    }
                }
                .pickerStyle(.segmented)

                Text(sandboxEnforcementHelpText)
                    .font(Stanford.caption(12))
                    .foregroundStyle(Stanford.coolGrey)
                    .fixedSize(horizontal: false, vertical: true)

                Picker("Read Scope", selection: sandboxReadScopeSelectionBinding) {
                    ForEach(ExecutionSandboxReadScope.allCases) { mode in
                        Text(mode.displayName).tag(mode.rawValue)
                    }
                }
                .pickerStyle(.segmented)
                .disabled(selectedSandboxEnforcement != .bestEffort)

                Text(selectedSandboxReadScope.helpText)
                    .font(Stanford.caption(12))
                    .foregroundStyle(Stanford.coolGrey)
                    .fixedSize(horizontal: false, vertical: true)

                Toggle("Allow Network In Sandbox", isOn: $sandboxAllowNetwork)
                    .disabled(selectedSandboxEnforcement == .off)

                Text(sandboxAllowNetwork
                    ? "Sandboxed agents can reach the network - required for the provider's model API and online tools."
                    : "Offline: the sandbox blocks all outbound network. Use only for fully local tasks; most agent runs will fail to reach their model.")
                    .font(Stanford.caption(12))
                    .foregroundStyle(Stanford.coolGrey)
                    .fixedSize(horizontal: false, vertical: true)

                Toggle("Also Sandbox Providers With Built-In Sandboxes", isOn: $sandboxLayerNativeProviders)
                    .disabled(selectedSandboxEnforcement == .off)

                Text("Layer ASTRA's sandbox over Codex and Cursor for defense-in-depth. Off by default - these providers already sandbox file writes, and double-confinement can break them. Antigravity is always sandboxed by ASTRA, since its own sandbox covers only the terminal.")
                    .font(Stanford.caption(12))
                    .foregroundStyle(Stanford.coolGrey)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var runtimeHostPrivacyBoundaryRow: some View {
        HStack(alignment: .center, spacing: 10) {
            Label(
                RuntimeGuardrailsPresentation.hostPrivacyTitle,
                systemImage: RuntimeGuardrailsPresentation.hostPrivacySystemImage
            )
            .font(Stanford.body(14).weight(.semibold))
            Spacer()
            Text(RuntimeGuardrailsPresentation.hostPrivacyStatus)
                .font(Stanford.caption(11).weight(.semibold))
                .foregroundStyle(Stanford.statusHealthy)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(Capsule().fill(Stanford.statusHealthy.opacity(0.10)))
        }
    }

    private var settingsDivider: some View {
        SubtleDivider()
    }

    /// Silent while the field is empty: an untouched Vertex form should read as
    /// unconfigured, not as wrong. Readiness still blocks on the empty case.
    private var vertexProjectIDIssue: String? {
        let trimmed = claudeVertexProjectID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return GCPProjectIDValidation.failure(for: trimmed)?.message
    }

    /// The options come from the default model's own reported capability, not
    /// a fixed enum — different models on the same provider can support
    /// different reasoning-effort scales.
    @ViewBuilder
    private func reasoningEffortSettings(for runtime: AgentRuntimeID) -> some View {
        let options = RuntimeModelAvailability.supportedReasoningEfforts(
            for: defaultModel,
            runtime: runtime,
            cache: runtimeModelCache
        ) ?? []
        if options.isEmpty {
            Text("\(RuntimeModelAvailability.displayName(for: defaultModel, runtime: runtime, cache: runtimeModelCache)) does not report reasoning-effort options.")
                .font(Stanford.caption(12))
                .foregroundStyle(Stanford.coolGrey)
                .fixedSize(horizontal: false, vertical: true)
        } else {
            let defaultOption = RuntimeModelAvailability.defaultReasoningEffort(
                for: defaultModel,
                runtime: runtime,
                cache: runtimeModelCache
            )
            // `""` is the stored form of "let the provider decide", so it needs
            // a row of its own: without one the picker cannot round-trip back
            // to the provider default once an explicit level has been saved.
            Picker("Default Reasoning Effort", selection: $defaultReasoningEffortRaw) {
                Text(defaultOption.map { "Default (\($0.capitalized))" } ?? "Default").tag("")
                ForEach(options, id: \.self) { option in
                    Text(option.capitalized).tag(option)
                }
            }
            Text("Applies to new tasks using \(runtime.displayName). Each task can still override it.")
                .font(Stanford.caption(12))
                .foregroundStyle(Stanford.coolGrey)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    private var antigravityRouteSettings: some View {
        Picker("Sign-in method", selection: $antigravityAuthModeRaw) {
            ForEach(AntigravityAuthMode.allCases) { mode in
                Label(mode.label, systemImage: mode.symbolName)
                    .tag(mode.rawValue)
            }
        }
        .onChange(of: antigravityAuthModeRaw) {
            Task { await refreshSharedRuntimeSetup(force: true) }
        }

        if antigravityAuthModeRaw == AntigravityAuthMode.adc.rawValue {
            AntigravityADCSetupPanel(model: antigravityADCSetup)
                .onAppear {
                    antigravityADCSetup.onConfigured = { Task { await refreshSharedRuntimeSetup(force: true) } }
                }
        }
    }

    @ViewBuilder
    private var claudeRouteSettings: some View {
        Picker("Route through", selection: $claudeProviderRaw) {
            ForEach(ClaudeProvider.allCases) { provider in
                Label(provider.label, systemImage: provider.symbolName)
                    .tag(provider.rawValue)
            }
        }
        .onChange(of: claudeProviderRaw) {
            Task { await refreshSharedRuntimeSetup(force: true) }
        }

        if selectedClaudeProvider == .vertex {
            TextField(
                "GCP Project ID",
                text: $claudeVertexProjectID,
                prompt: Text("my-gcp-project")
            )
            // Shown while typing rather than only at readiness: the value that
            // caused this check to exist was eleven pasted copies of a real
            // project ID, and the field looked fine because the overflow was
            // scrolled out of sight.
            if let projectIssue = vertexProjectIDIssue {
                Text(projectIssue)
                    .font(Stanford.caption(12))
                    .foregroundStyle(Stanford.errorRed)
                    .fixedSize(horizontal: false, vertical: true)
            }
            TextField(
                "Region",
                text: $claudeVertexRegion,
                prompt: Text("us-east5 or global")
            )

            Text("Vertex model aliases")
                .font(Stanford.caption(12).weight(.semibold))
                .foregroundStyle(Stanford.coolGrey)
                .padding(.top, 2)
            Text("Use Vertex IDs such as `claude-opus-4-6@default`; plain Anthropic model names do not resolve on Vertex.")
                .font(Stanford.caption(12))
                .foregroundStyle(Stanford.coolGrey)
                .fixedSize(horizontal: false, vertical: true)

            TextField(
                "Opus alias",
                text: $claudeVertexOpusModel,
                prompt: Text("claude-opus-4-6@default")
            )
            TextField(
                "Sonnet alias",
                text: $claudeVertexSonnetModel,
                prompt: Text("claude-sonnet-4-6@default")
            )
            TextField(
                "Haiku alias",
                text: $claudeVertexHaikuModel,
                prompt: Text("claude-haiku-4-5@20251001")
            )

            Text("ASTRA injects the Vertex project, region, and model alias environment variables when it starts Claude Code. Authentication comes from `gcloud auth application-default login`.")
                .font(Stanford.caption(12))
                .foregroundStyle(Stanford.coolGrey)
                .fixedSize(horizontal: false, vertical: true)
        } else {
            Text("Anthropic routing uses the Claude Code CLI session on this Mac. Authenticate or refresh the account with `claude /login`.")
                .font(Stanford.caption(12))
                .foregroundStyle(Stanford.coolGrey)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func providerPathRow(
        title: String,
        path: Binding<String>,
        prompt: String,
        detectedPath: String,
        detectAction: @escaping () -> Void,
        saveAction: (() -> Void)? = nil,
        hasUnsavedChanges: Bool = false
    ) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .center, spacing: 12) {
                Text(title)
                    .font(Stanford.body(13).weight(.semibold))
                Spacer()
                TextField(title, text: path, prompt: Text(prompt))
                    .textFieldStyle(.roundedBorder)
                    .multilineTextAlignment(.trailing)
                    .frame(minWidth: 280, maxWidth: 420)
                    .textSelection(.enabled)
                    .onSubmit {
                        saveAction?()
                        Task { await refreshSharedRuntimeSetup(force: true) }
                    }
                if let saveAction {
                    Button("Save") {
                        saveAction()
                        Task { await refreshSharedRuntimeSetup(force: true) }
                    }
                    .disabled(!hasUnsavedChanges)
                }
                Button {
                    detectAction()
                } label: {
                    Label("Detect", systemImage: "magnifyingglass")
                }
            }

            if !detectedPath.isEmpty {
                Label {
                    Text("Detected: \(detectedPath)")
                        .font(Stanford.caption(12))
                } icon: {
                    Image(systemName: "checkmark.circle.fill")
                }
                .foregroundStyle(Stanford.coolGrey)
            }
        }
    }

    private func startRuntimeSetup() async {
        loadProviderPathDrafts()
        detectClaudeCLI(refresh: false)
        detectCopilotCLI(refresh: false)
        settingsRuntimeSetup.attach(preflightCache: preflightCache)
        await settingsRuntimeSetup.refreshAndWait(force: false)
    }

    private func refreshSharedRuntimeSetup(force: Bool) async {
        await settingsRuntimeSetup.refreshAndWait(force: force)
    }

    private func syncSelectedRuntime() {
        let runtime = settingsRuntimeSetup.selectedRuntime
        defaultRuntimeID = runtime.rawValue
        alignDefaultModelsWithRuntime(resetToRuntimeSuggestion: true)
    }

    private func refreshModelAvailabilityIfReady() async {
        guard let report = settingsRuntimeSetup.readinessReport, report.state != .blocked else { return }
        let configuration = readinessConfiguration
        guard report.checks.contains(where: {
            $0.id == configuration.runtimeReadinessCheckID && $0.state == .ready
        }) else {
            return
        }
        _ = await AgentRuntimeAdapterRegistry
            .adapter(for: configuration.runtime)
            .modelAvailabilityCheck(configuration: configuration)
        alignDefaultModelsWithRuntime()
    }

    private var readinessConfiguration: RuntimeReadinessConfiguration {
        RuntimeReadinessConfiguration(
            runtime: selectedRuntime,
            providerSettings: providerSettingsForReadiness,
            claudeProvider: selectedClaudeProvider,
            vertexProjectID: claudeVertexProjectID,
            vertexRegion: claudeVertexRegion,
            vertexOpusModel: claudeVertexOpusModel,
            vertexSonnetModel: claudeVertexSonnetModel,
            vertexHaikuModel: claudeVertexHaikuModel,
            antigravityAuthMode: AntigravityAuthMode(rawValue: antigravityAuthModeRaw) ?? .consumer,
            antigravityADCProject: AntigravityADCProjectStore.load()
        )
    }

    private var providerSettingsForReadiness: AgentRuntimeProviderSettings {
        var settings = RuntimeProviderSettingsStore.settings()
        settings.setExecutablePath(claudePath, for: .claudeCode)
        settings.setExecutablePath(copilotPath, for: .copilotCLI)
        return settings
    }

    private var selectedRuntime: AgentRuntimeID {
        AgentRuntimeAdapterRegistry.registeredRuntime(rawValue: defaultRuntimeID)
    }

    private var selectedClaudeProvider: ClaudeProvider {
        ClaudeProvider(rawValue: claudeProviderRaw) ?? .anthropic
    }

    private var selectedBudgetEnforcementMode: BudgetEnforcementMode {
        BudgetEnforcementMode(rawValue: budgetEnforcementModeRaw) ?? TaskExecutionDefaults.budgetEnforcementMode
    }

    private var selectedSandboxEnforcement: ExecutionSandboxEnforcement {
        ExecutionSandboxEnforcement.normalized(sandboxEnforcementRaw)
    }

    private var selectedSandboxReadScope: ExecutionSandboxReadScope {
        switch selectedSandboxEnforcement {
        case .off:
            return .open
        case .bestEffort:
            return ExecutionSandboxReadScope.normalized(sandboxReadScopeRaw)
        case .strict:
            return .enforce
        }
    }

    private var selectedSandboxResolution: ExecutionSandboxResolution {
        ExecutionSandboxSettings.resolve(
            permissionPolicy: PermissionPolicy.fromAgentPolicyLevel(selectedDefaultPolicyLevel),
            storedEnforcement: selectedSandboxEnforcement,
            storedAllowNetwork: sandboxAllowNetwork,
            storedLayerNativeProviders: sandboxLayerNativeProviders,
            storedReadScope: selectedSandboxReadScope
        )
    }

    private var sandboxEnforcementHelpText: String {
        "\(selectedSandboxEnforcement.helpText) \(selectedSandboxResolution.effectiveSummary)"
    }

    private var sandboxEnforcementSelectionBinding: Binding<String> {
        Binding(
            get: { ExecutionSandboxEnforcement.normalized(sandboxEnforcementRaw).rawValue },
            set: { sandboxEnforcementRaw = ExecutionSandboxEnforcement.normalized($0).rawValue }
        )
    }

    private var sandboxReadScopeSelectionBinding: Binding<String> {
        Binding(
            get: { selectedSandboxReadScope.rawValue },
            set: { sandboxReadScopeRaw = ExecutionSandboxReadScope.normalized($0).rawValue }
        )
    }

    private var selectedDefaultPolicyLevel: AgentPolicyLevel {
        AgentPolicyLevel.normalized(defaultAgentPolicyLevelRaw).userFacingLevel
    }

    private var defaultPolicySelectionBinding: Binding<String> {
        Binding(
            get: { AgentPolicyLevel.normalized(defaultAgentPolicyLevelRaw).userFacingLevel.rawValue },
            set: { defaultAgentPolicyLevelRaw = AgentPolicyLevel.normalized($0).userFacingLevel.rawValue }
        )
    }

    private var runtimeModelCache: RuntimeModelAvailabilityCache {
        _ = runtimeModelCacheRevision
        return RuntimeModelAvailabilityCache.appStorage(
            cachedClaudeModelsJSON: claudeAvailableModels,
            cachedCopilotModelsJSON: copilotAvailableModels
        )
    }

    private func alignDefaultModelsWithRuntime(resetToRuntimeSuggestion: Bool = false) {
        let runtime = AgentRuntimeAdapterRegistry.registeredRuntime(rawValue: defaultRuntimeID)
        let previousDefaultModel = defaultModel
        let previousValidationModel = validationModel
        if resetToRuntimeSuggestion {
            defaultModel = RuntimeModelAvailability.modelForRuntimeSwitch(
                currentModel: defaultModel,
                to: runtime,
                cache: runtimeModelCache
            )
            validationModel = RuntimeModelAvailability.modelForRuntimeSwitch(
                currentModel: validationModel,
                to: runtime,
                cache: runtimeModelCache
            )
        } else {
            defaultModel = RuntimeModelAvailability.normalizedModel(
                defaultModel,
                for: runtime,
                cache: runtimeModelCache
            )
            validationModel = RuntimeModelAvailability.normalizedModel(
                validationModel,
                for: runtime,
                cache: runtimeModelCache
            )
        }
        AppLogger.breadcrumb(action: "settings_runtime_models_aligned", category: "UI", fields: [
            "source": resetToRuntimeSuggestion ? "runtime_switch" : "model_cache_refresh",
            "runtime": runtime.rawValue,
            "previous_default_model": previousDefaultModel,
            "default_model": defaultModel,
            "default_model_changed": String(previousDefaultModel != defaultModel),
            "previous_validation_model": previousValidationModel,
            "validation_model": validationModel,
            "validation_model_changed": String(previousValidationModel != validationModel)
        ], level: previousDefaultModel == defaultModel && previousValidationModel == validationModel ? .debug : .info)
    }

    private func providerPathBinding(for runtime: AgentRuntimeID) -> Binding<String> {
        switch runtime {
        case .claudeCode:
            return Binding(
                get: { claudePath },
                set: { value in
                    claudePath = value
                    providerPathDrafts[runtime] = value
                }
            )
        case .copilotCLI:
            return Binding(
                get: { copilotPath },
                set: { value in
                    copilotPath = value
                    providerPathDrafts[runtime] = value
                }
            )
        default:
            break
        }

        return Binding(
            get: {
                providerPathDrafts[runtime] ?? RuntimeProviderSettingsStore.executablePath(for: runtime)
            },
            set: { value in
                providerPathDrafts[runtime] = value
            }
        )
    }

    private func loadProviderPathDrafts() {
        for runtime in AgentRuntimeAdapterRegistry.runtimeIDs {
            providerPathDrafts[runtime] = RuntimeProviderSettingsStore.executablePath(for: runtime)
        }
    }

    private func detectProviderCLI(_ runtime: AgentRuntimeID) {
        let descriptor = AgentRuntimeAdapterRegistry.descriptor(for: runtime)
        let detected = RuntimePathResolver.detectExecutablePath(named: descriptor.executableName)
        guard !detected.isEmpty else { return }
        detectedProviderPaths[runtime] = detected
        if providerPathDrafts[runtime, default: ""].isEmpty {
            providerPathDrafts[runtime] = detected
            RuntimeProviderSettingsStore.setExecutablePath(detected, for: runtime)
        }
    }

    private func saveProviderPathDraft(for runtime: AgentRuntimeID) {
        let value = providerPathDrafts[runtime] ?? ""
        RuntimeProviderSettingsStore.setExecutablePath(value, for: runtime)
    }

    private func hasUnsavedProviderPathDraft(for runtime: AgentRuntimeID) -> Bool {
        ProviderPathPersistenceState.hasUnsavedDraft(
            draft: providerPathDrafts[runtime],
            persisted: RuntimeProviderSettingsStore.executablePath(for: runtime)
        )
    }

    private func detectCLI(for runtime: AgentRuntimeID) {
        switch runtime {
        case .claudeCode:
            detectClaudeCLI(refresh: true)
        case .copilotCLI:
            detectCopilotCLI(refresh: true)
        default:
            detectProviderCLI(runtime)
            Task { await refreshSharedRuntimeSetup(force: true) }
        }
    }

    private func detectClaudeCLI(refresh: Bool) {
        let path = RuntimePathResolver.detectClaudePath()
        if FileManager.default.isExecutableFile(atPath: path) {
            detectedPath = path
            if claudePath.isEmpty { claudePath = path }
            if refresh {
                Task { await refreshSharedRuntimeSetup(force: true) }
            }
        }
    }

    private func detectCopilotCLI(refresh: Bool) {
        let detected = CopilotCLIRuntime.detectPath()
        if !detected.isEmpty {
            detectedCopilotPath = detected
            if copilotPath.isEmpty { copilotPath = detected }
            if refresh {
                Task { await refreshSharedRuntimeSetup(force: true) }
            }
        }
    }

    private func detectedProviderPath(for runtime: AgentRuntimeID) -> String {
        switch runtime {
        case .claudeCode: detectedPath
        case .copilotCLI: detectedCopilotPath
        default: detectedProviderPaths[runtime] ?? ""
        }
    }
}

/// The user's label that a runtime is approved for PHI and other sensitive
/// data. Stored per runtime and shown in the composer's provider selector;
/// ASTRA does not verify the claim or block runs on it.
private struct SensitiveDataApprovalRow: View {
    let runtime: AgentRuntimeID
    @State private var approved: Bool

    init(runtime: AgentRuntimeID) {
        self.runtime = runtime
        _approved = State(initialValue: RuntimeProviderSettingsStore.isSensitiveDataApproved(for: runtime))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle("Approved for PHI and sensitive data", isOn: $approved)
                .onChange(of: approved) {
                    RuntimeProviderSettingsStore.setSensitiveDataApproved(approved, for: runtime)
                    AppLogger.breadcrumb(action: "runtime_sensitive_data_approval_changed", category: "UI", fields: [
                        "runtime": runtime.rawValue,
                        "approved": String(approved)
                    ])
                }
            Text("Mark \(runtime.displayName) when your organization has approved it for protected health information or other sensitive data. The composer's provider selector shows this label. ASTRA does not verify it.")
                .font(Stanford.caption(12))
                .foregroundStyle(Stanford.coolGrey)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct SettingsRuntimeCard<Content: View>: View {
    let title: String
    let subtitle: String?
    private let content: () -> Content

    init(
        title: String,
        subtitle: String? = nil,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.title = title
        self.subtitle = subtitle
        self.content = content
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(Stanford.body(15).weight(.semibold))
                    .foregroundStyle(Stanford.black)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(Stanford.caption(12))
                        .foregroundStyle(Stanford.coolGrey)
                }
            }

            content()
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Stanford.cardBackground)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(Stanford.borderRest, lineWidth: 1)
        )
    }
}

private extension RuntimeReadinessConfiguration {
    var runtimeReadinessCheckID: String {
        AgentRuntimeAdapterRegistry.adapter(for: runtime).readinessCheckID
    }
}
