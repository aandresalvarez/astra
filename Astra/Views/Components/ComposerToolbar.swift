import SwiftUI
import ASTRACore
import ASTRAModels
import ASTRAPersistence

struct ComposerTaskStatusPresentation {
    let label: String
    let icon: String
    let color: Color
    let help: String
}

enum ComposerToolbarPresentation {
    /// The first and last controls sit on the text's margins, so the add
    /// button, the text and the dock strip above share one leading edge.
    static let horizontalPadding = TaskComposerPresentation.inputHorizontalPadding
    /// Less above than below: the text's own bottom padding already separates
    /// it from the controls, and the bordered add button needs room from the
    /// card's corner.
    static let topPadding: CGFloat = 4
    static let bottomPadding: CGFloat = 10
    static let controlSpacing: CGFloat = 8
    static let addButtonSize: CGFloat = 30
    static let addButtonFrameSize: CGFloat = 32
    static let addButtonCornerRadius: CGFloat = 9
    static let addIconSize: CGFloat = 14
    static let addButtonUsesRoundedSquare = true
    static let addButtonUsesBorderedChrome = true
    static let addButtonUsesBackgroundFill = false
    static let chipHorizontalPadding: CGFloat = 10
    static let chipVerticalPadding: CGFloat = 6
    static let chipCornerRadius: CGFloat = 10
    static let chipFontSize: CGFloat = 12
    static let chipIconSize: CGFloat = 11
    static let runtimePillUsesBorderedChrome = true
    static let runtimePillUsesBackgroundFill = false
    static let taskStatusPillUsesBorderedChrome = true
    static let menuControlsUsePlainButtonStyle = true
    static let permissionHorizontalPadding: CGFloat = 10
    static let permissionFontSize: CGFloat = 13
    static let permissionIconSize: CGFloat = 12
    static let submitButtonSize: CGFloat = 30
    static let submitIconSize: CGFloat = 13
    static let permissionModeUsesFlatChrome = true

    static func permissionModeLabel(for level: AgentPolicyLevel) -> String {
        level.userFacingLevel.displayName
    }

    static func permissionModeHelp(for level: AgentPolicyLevel) -> String {
        level.userFacingLevel.shortDescription
    }

    /// How the capabilities menu shows `skill`. A plugin supplies its
    /// projected skills and the rows its activations name as a component's
    /// override: neither is a task's to pin (`AgentTask.storableSkills`
    /// refuses an override), so the item is locked, and checked while the
    /// plugin supplying it is on.
    struct SkillMenuItem: Equatable {
        let isEnabled: Bool
        let isPluginOwned: Bool
    }

    static func skillMenuItem(_ skill: Skill, selected: [Skill], workspace: Workspace?) -> SkillMenuItem {
        if PluginRuntimeProjection.isProjected(skill) { return SkillMenuItem(isEnabled: true, isPluginOwned: true) }
        if let workspace, WorkspaceCapabilityActivation.overridingRowIDs(of: workspace).contains(skill.id) {
            let onWithPlugin = WorkspaceCapabilityActivation.activations(of: workspace).contains {
                $0.isEnabled && $0.overridingRowIDs.contains(skill.id.uuidString)
            }
            return SkillMenuItem(isEnabled: onWithPlugin, isPluginOwned: true)
        }
        return SkillMenuItem(isEnabled: selected.contains { $0.id == skill.id }, isPluginOwned: false)
    }
}

/// Shared bottom toolbar for both new-task and follow-up composers.
struct ComposerToolbar: View {
    // MARK: - Required

    let model: String
    var reasoningEffort: String? = nil
    var runtimeID: String = AgentRuntimeID.claudeCode.rawValue
    /// The runtime a send actually uses, when it can differ from the chip's:
    /// the new-task composer submits through the worker role profile, which
    /// may name its own runtime. PHI approval is shown for this one, since it
    /// is where the request goes.
    var submissionRuntimeID: String?
    let budget: Int
    var skills: [Skill] = []
    var availableSkills: [Skill] = []
    var workspace: Workspace?
    var runtimeReadinessStates: [AgentRuntimeID: RuntimeReadinessState] = [:]
    var runtimeEligibilityPreviewState = RuntimeEligibilityPreviewState.idle
    var runtimeEligibilityPreviewSignature: String?
    var taskStatus: TaskStatus?
    var taskStatusOverride: ComposerTaskStatusPresentation? = nil
    /// The decision dock above the composer owns the task status while it is
    /// visible; showing the pill too duplicates (and can contradict) it.
    var showsTaskStatusPill: Bool = true
    let isRunning: Bool
    var hasInput: Bool
    let onAttachFile: () -> Void
    let onPasteClipboard: () -> Void
    let onSend: () -> Void

    // MARK: - Optional callbacks

    var onStop: (() -> Void)?
    var onModelChange: ((String) -> Void)?
    var onReasoningEffortChange: ((String?) -> Void)?
    /// A runtime switch, with the model the user picked alongside it (nil
    /// lets the switch resolve one). One transition, so the parent's
    /// `*_runtime_changed` breadcrumb records the model actually selected.
    var onRuntimeChange: ((String, String?) -> Void)?
    /// Set by an existing task's composer: a switch from a runtime approved
    /// for PHI to one that is not waits for the user to acknowledge the risk.
    var sensitiveDataSwitchGuard: RuntimeSensitiveDataSwitchGuard?
    var onBudgetChange: ((Int) -> Void)?
    var onRemoveSkill: ((Skill) -> Void)?
    var onToggleSkill: ((Skill, Bool) -> Void)?
    var onManageSkills: (() -> Void)?

    // MARK: - Permission mode (new task composer)

    @Binding var skipPermissions: Bool
    @Binding var policyLevelRaw: String
    @Binding var useAgentTeam: Bool
    @Binding var teamSize: Int
    @Binding var isPlanMode: Bool
    var isPlanModeDisabled: Bool = false
    var planModeHelp: String = "Turn on Goal Mode to define and approve a goal before execution"
    var onPolicyLevelChange: ((AgentPolicyLevel) -> Void)?
    var consultationMode: Binding<Bool>?
    var consultationModeDisabled = false
    /// The task or saved draft this composer sends for; decides whether
    /// Consult can start. Nil for a new composer with no draft yet.
    var consultationTask: AgentTask?

    // MARK: - Submit button style

    var submitIcon: String = "arrow.up.circle.fill"
    var submitTitle: String?          // nil = icon-only send button
    /// Nil takes the accent of the window.
    var submitColor: Color?
    var showSecurityGate: Bool = false
    var showPermissionControls: Bool = false

    // MARK: - SSH connections

    var sshConnections: [SSHConnection] = []

    @AppStorage(AppStorageKeys.budgetEnforcementMode) private var budgetEnforcementModeRaw = TaskExecutionDefaults.budgetEnforcementMode.rawValue
    @AppStorage(AppStorageKeys.claudeAvailableModels) private var claudeAvailableModels = ""
    @AppStorage(AppStorageKeys.copilotAvailableModels) private var copilotAvailableModels = ""
    @AppStorage(AppStorageKeys.runtimeModelCacheRevision) private var runtimeModelCacheRevision = 0
    @AppStorage(AppStorageKeys.defaultAgentPolicyLevel) private var globalDefaultPolicyLevelRaw = AgentPolicyLevel.review.rawValue
    /// Read the way admission reads it, and kept current below: the menu must
    /// follow a change made in Settings without waiting for another redraw.
    @State private var sandboxEnforcement = TaskWorkspaceConsultationAvailability.storedSandboxEnforcement()
    @State private var isPlusHovered = false
    @State private var isPolicySheetPresented = false
    @State private var isModelSelectorPresented = false
    @State private var modelSelectorOpenedAt: UInt64?
    @State private var modelSelectorCatalogStore = ModelSelectorCatalogStore()
    @State private var sensitiveDataSwitchPrompt = RuntimeSensitiveDataSwitchPrompt()
    @Environment(\.openSettings) private var openSettings
    @Environment(\.colorScheme) private var colorScheme

    private var submitFill: Color { submitColor ?? Stanford.workspaceAccent }
    /// The accent is light in dark mode, where white on it is hard to read.
    private var submitGlyph: Color { colorScheme == .dark ? .black : .white }
    /// The model chip is a soft capsule.
    private static let modelChipRadius: CGFloat = 16

    var body: some View {
        // Debug-level: this body runs on every composer keystroke. Lines above
        // one frame show whether the selector's per-click cost is the toolbar.
        PerformanceTelemetry.measure(
            ModelSelectorTelemetry.toolbarBodyEvent,
            thresholdMilliseconds: PerformanceTelemetry.uiFrameThresholdMilliseconds,
            fields: ["runtime": runtimeID]
        ) {
            toolbarContent
        }
    }

    /// Scalar settings only (sandbox mode, branch, tests, hooks), so it is
    /// cheap enough for `body`.
    private var consultationAvailability: TaskWorkspaceConsultationAvailability {
        TaskWorkspaceConsultationAvailability.resolve(sandboxEnforcement: sandboxEnforcement, task: consultationTask)
    }

    private var toolbarContent: some View {
        HStack(spacing: ComposerToolbarPresentation.controlSpacing) {
            plusMenu

            if showSecurityGate || showPermissionControls {
                permissionModeButton
            }

            if let consultationMode, workspace != nil {
                let consultation = ComposerConsultationMenuPresentation(
                    isConsult: consultationMode.wrappedValue, availability: consultationAvailability)
                consultationMenu(consultationMode, consultation)
                .disabled(isRunning || consultationModeDisabled || isPlanMode)
                .help(consultation.help)
                .accessibilityLabel("Workspace access")
                .accessibilityValue(consultation.accessibilityValue)
                .accessibilityIdentifier("WorkspaceConsultationMode")
            }

            Spacer(minLength: ComposerToolbarPresentation.controlSpacing)

            if showsTaskStatusPill {
                taskStatusPill
            }
            // First in line for the room that is left, so the spacer does not
            // take half of it. Beside Details and the shelf the composer is
            // narrow: the name of the provider gives way, never the permission
            // level or the send button.
            runtimeStatusPill.layoutPriority(1)
            submitArea
        }
        .padding(.horizontal, ComposerToolbarPresentation.horizontalPadding)
        .padding(.top, ComposerToolbarPresentation.topPadding)
        .padding(.bottom, ComposerToolbarPresentation.bottomPadding)
        .sheet(isPresented: $isPolicySheetPresented) {
            AgentPolicySheet(
                runtime: resolvedRuntime,
                model: model,
                workspace: workspace,
                skills: skills,
                selectedPolicyLevelRaw: $policyLevelRaw,
                globalDefaultLevelRaw: $globalDefaultPolicyLevelRaw,
                skipPermissions: $skipPermissions,
                onPolicyLevelChange: onPolicyLevelChange
            )
        }
        .runtimeSensitiveDataSwitchAlert(sensitiveDataSwitchPrompt)
        // On the toolbar, which is always present, so the Work/Consult
        // control follows a Settings change without waiting for a redraw.
        .onReceive(NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
            .receive(on: RunLoop.main)) { _ in
            let stored = TaskWorkspaceConsultationAvailability.storedSandboxEnforcement()
            if stored != sandboxEnforcement { sandboxEnforcement = stored }
        }
    }

    // MARK: - Work / Consult

    private func consultationMenu(
        _ consultationMode: Binding<Bool>, _ consultation: ComposerConsultationMenuPresentation
    ) -> some View {
        AppMenu(name: "Workspace access", startsAtCurrent: true) {
            // Toggles, not a Picker: a menu disables a toggle item,
            // and an unavailable Consult must not be choosable.
            Toggle(isOn: Binding(get: { !consultationMode.wrappedValue },
                set: { if $0 { consultationMode.wrappedValue = false } })) { consultationChoice("Work", "hammer") }
            Toggle(isOn: Binding(get: { consultationMode.wrappedValue },
                set: { if $0 { consultationMode.wrappedValue = true } })) { consultationChoice("Consult", "text.bubble") }
                .disabled(consultation.consultChoiceDisabled)
            if let note = consultation.menuNote {
                MenuDivider()
                MenuNote(note)
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: consultation.systemImage)
                Text(consultation.title)
                Image(systemName: "chevron.down").font(Stanford.ui(9))
            }
            .font(Stanford.ui(13))
            .foregroundStyle(Stanford.workspaceAccent)
        }
        .menuStyle(.borderlessButton)
        .buttonStyle(.plain)
        .fixedSize()
    }

    private func consultationChoice(_ title: String, _ systemImage: String) -> some View {
        Label(title, systemImage: systemImage)
    }

    // MARK: - Plus Menu

    private var plusMenu: some View {
        AppMenu(name: "Composer actions") {
            Button {
                onAttachFile()
            } label: {
                Label("Add files or photos", systemImage: "paperclip")
            }

            Button {
                onPasteClipboard()
            } label: {
                Label("Paste from clipboard", systemImage: "doc.on.clipboard")
            }

            if showPermissionControls {
                MenuDivider()

                Toggle(isOn: $isPlanMode) {
                    Label(isPlanMode ? "Goal mode on" : "Goal mode off", systemImage: "target")
                }
                .disabled(isPlanModeDisabled)

                Toggle(isOn: $useAgentTeam) {
                    Label(useAgentTeam ? "Agent team on" : "Agent team off", systemImage: "person.3")
                }

                if useAgentTeam {
                    MenuGroup("Team size: \(teamSize)", systemImage: "number") {
                        ForEach(2...5, id: \.self) { size in
                            Button("\(size) teammates") { teamSize = size }
                        }
                    }
                }
            }

            MenuDivider()
            let taskCapabilities = composerMenuCapabilities
            if !taskCapabilities.isEmpty || onManageSkills != nil {
                MenuGroup(capabilitiesMenuTitle, systemImage: skills.isEmpty ? "puzzlepiece" : "puzzlepiece.fill") {
                    if taskCapabilities.isEmpty {
                        MenuFact("No task capabilities available", systemImage: "puzzlepiece")
                    }

                    ForEach(taskCapabilities) { skill in
                        // A plugin's skill is on for every task while its
                        // plugin is on in the workspace; the Plugins screen
                        // turns it off, not this menu.
                        let item = ComposerToolbarPresentation.skillMenuItem(skill, selected: skills, workspace: workspace)
                        let isPluginSkill = item.isPluginOwned
                        let isEnabled = item.isEnabled
                        MenuChoice(skill.name, isCurrent: isEnabled) { onToggleSkill?(skill, !isEnabled) }
                        .disabled(isPluginSkill)
                        .help(isPluginSkill ? "On while its plugin is on in this workspace" : "")
                    }

                    if onManageSkills != nil {
                        MenuDivider()
                        Button {
                            onManageSkills?()
                        } label: {
                            Label("Manage capabilities\u{2026}", systemImage: "gearshape")
                        }
                    }
                }
            }

            if !sshConnections.isEmpty {
                MenuDivider()
                MenuGroup(remoteMachinesTitle, systemImage: "point.3.connected.trianglepath.dotted") {
                    ForEach(sshConnections) { conn in
                        let isOk = conn.lastTestResult == true
                        MenuFact(
                            "\(conn.displayLabel) - \(conn.host)", systemImage: isOk ? "circle.fill" : "circle",
                            iconColor: isOk ? Stanford.paloAltoGreen : Stanford.coolGrey
                        )
                    }
                }
            }
        } label: {
            Image(systemName: "plus")
                .font(Stanford.ui(ComposerToolbarPresentation.addIconSize, weight: .semibold))
                .frame(
                    width: ComposerToolbarPresentation.addButtonSize,
                    height: ComposerToolbarPresentation.addButtonSize
                )
        }
        // A button-style menu, so SwiftUI lays the label out. A borderless
        // menu is an AppKit pop-up button: it placed the glyph itself, left
        // of centre in the bordered box.
        .menuStyle(.button)
        .menuIndicator(.hidden)
        .buttonStyle(ComposerAddButtonStyle(isHovered: isPlusHovered))
        .fixedSize()
        .onHover { isPlusHovered = $0 }
        .help("Add files, paste from clipboard, or adjust task options")
        .accessibilityLabel("Composer actions")
    }

    // MARK: - Provider / Model Pill

    private var runtimeStatusPill: some View {
        providerModelPill(compact: false)
    }

    @ViewBuilder
    private var taskStatusPill: some View {
        if let presentation = resolvedTaskStatusPresentation {
            let shape = RoundedRectangle(
                cornerRadius: ComposerToolbarPresentation.chipCornerRadius,
                style: .continuous
            )
            HStack(spacing: 5) {
                Image(systemName: presentation.icon)
                    .font(Stanford.ui(ComposerToolbarPresentation.chipIconSize))
                Text(presentation.label)
                    .font(Stanford.chatMeta(ComposerToolbarPresentation.chipFontSize))
                    .lineLimit(1)
            }
            .foregroundStyle(presentation.color)
            .padding(.horizontal, ComposerToolbarPresentation.chipHorizontalPadding)
            .padding(.vertical, ComposerToolbarPresentation.chipVerticalPadding)
            .background(presentation.color.opacity(0.075))
            .clipShape(shape)
            .overlay(
                shape.stroke(presentation.color.opacity(Stanford.strokeActive), lineWidth: 1)
            )
            .help(presentation.help)
            .accessibilityLabel("Task status")
            .accessibilityValue(presentation.label)
        }
    }

    private var resolvedTaskStatusPresentation: ComposerTaskStatusPresentation? {
        if let taskStatusOverride { return taskStatusOverride }
        guard let taskStatus else { return nil }
        return taskStatusPresentation(for: taskStatus)
    }

    private func providerModelPill(compact: Bool) -> some View {
        let shape = RoundedRectangle(
            cornerRadius: Self.modelChipRadius,
            style: .continuous
        )

        return Button {
            if !isModelSelectorPresented {
                modelSelectorOpenedAt = DispatchTime.now().uptimeNanoseconds
            }
            isModelSelectorPresented.toggle()
        } label: {
            // Each label hugs its content, so the chip does too.
            ViewThatFits(in: .horizontal) {
                runtimeStatusLabel(style: .full)
                runtimeStatusLabel(style: .medium)
                runtimeStatusLabel(style: .iconOnly)
            }
            .foregroundStyle(runtimePillColor)
        }
        .buttonStyle(.plain)
        .popover(isPresented: $isModelSelectorPresented, arrowEdge: .top) {
            modelSelectorPopover.menuSurface()
        }
        .padding(.horizontal, compact ? 9 : ComposerToolbarPresentation.chipHorizontalPadding)
        .padding(.vertical, ComposerToolbarPresentation.chipVerticalPadding)
        .background(runtimePillBackground)
        .clipShape(shape)
        .overlay(
            shape.stroke(runtimePillStroke, lineWidth: 1)
        )
        .help(runtimeStatusHelp)
        .accessibilityLabel("Provider and model")
        .accessibilityValue(selectedRuntimeApprovesSensitiveData
            ? "\(runtimeStatusText(includeRuntime: true)), \(ModelSelectorPresentation.sensitiveDataStatus(approved: true))"
            : runtimeStatusText(includeRuntime: true))
    }

    // MARK: - Model selector popover

    private var modelSelectorCatalog: ModelSelectorCatalog {
        modelSelectorCatalogStore.catalog(
            cache: runtimeModelCache,
            currentRuntime: resolvedRuntime,
            currentModel: model
        )
    }

    private var modelSelectorPopover: some View {
        let catalog = modelSelectorCatalog
        let providers = AgentRuntimeAdapterRegistry.runtimeIDs.map { runtime in
            ModelSelectorProviderRow(
                runtime: runtime,
                title: runtime.displayName,
                availability: ModelSelectorProviderAvailability.resolve(
                    readinessKnown: !runtimeReadinessStates.isEmpty,
                    allowsLaunch: runtimeReadinessStates[runtime]?.allowsTaskLaunch == true,
                    blockedReason: runtimeBlockedReason(for: runtime)
                ),
                modelCount: catalog.modelCount(for: runtime),
                isCurrent: runtime == resolvedRuntime,
                approvesSensitiveData: RuntimeProviderSettingsStore.isSensitiveDataApproved(for: runtime)
            )
        }
        let suggestion = compatibleSuggestedRuntime.map { runtime in
            ModelSelectorSuggestion(title: "Switch to \(runtime.displayName)") {
                switchProvider(to: runtime)
            }
        }

        return ModelSelectorPopover(
            providers: providers,
            catalog: catalog,
            reasoningChoices: modelSelectorReasoningChoices,
            suggestion: suggestion,
            showsBudgetFooter: RuntimeBudgetPresentation.isEnabled(budget),
            sensitiveDataRuntime: sensitiveDataRuntime,
            onSelect: { runtime, modelID in
                if runtime != resolvedRuntime {
                    requestRuntimeChange(to: runtime, model: modelID)
                } else {
                    onModelChange?(modelID)
                    alignReasoningEffort(model: modelID, runtime: runtime)
                }
            },
            onSetup: { openSettings() },
            openedAt: modelSelectorOpenedAt,
            budgetFooter: { budgetMenus }
        )
    }

    /// Makes `runtime` the selection with the model it resolves to, then keeps
    /// the reasoning effort valid for that model.
    private func switchProvider(to runtime: AgentRuntimeID) {
        guard runtime != resolvedRuntime else { return }
        let switchedModel = RuntimeModelAvailability.modelForRuntimeSwitch(
            currentModel: model,
            to: runtime,
            cache: runtimeModelCache
        )
        requestRuntimeChange(to: runtime, model: switchedModel)
    }

    /// Every provider switch goes through here, so none can skip the PHI
    /// acknowledgement. The popover closes first: the alert belongs to the
    /// window, not to a popover that may still be on screen.
    private func requestRuntimeChange(to runtime: AgentRuntimeID, model newModel: String) {
        let isWaiting = sensitiveDataSwitchPrompt.request(
            RuntimeSensitiveDataSwitchRequest(previous: resolvedRuntime, next: runtime, model: newModel),
            guard: sensitiveDataSwitchGuard
        ) {
            applyRuntimeChange(to: runtime, model: newModel)
        }
        if isWaiting { isModelSelectorPresented = false }
    }

    private func applyRuntimeChange(to runtime: AgentRuntimeID, model newModel: String) {
        onRuntimeChange?(runtime.rawValue, newModel)
        alignReasoningEffort(model: newModel, runtime: runtime)
    }

    /// Reasoning levels differ per model, so a pick made for the previous
    /// model must be re-resolved for the new one on both composers: the task
    /// composer's `onModelChange` only writes the model.
    private func alignReasoningEffort(model newModel: String, runtime: AgentRuntimeID) {
        let resolved = modelSelectorCatalog.resolvedReasoningEffort(
            reasoningEffort,
            model: newModel,
            runtime: runtime
        )
        if resolved != reasoningEffort {
            onReasoningEffortChange?(resolved)
        }
    }

    /// Reasoning efforts for the model that is currently selected. Antigravity
    /// encodes effort in the model id, every other provider keeps it separate.
    private var modelSelectorReasoningChoices: [ModelSelectorReasoningChoice] {
        if resolvedRuntime == .antigravityCLI {
            let groups = antigravityModelGroups
            let selection = AntigravityCLIRuntime.currentSelection(model: model, groups: groups)
            guard let group = groups.first(where: { $0.baseID == selection.baseID }) else { return [] }
            return group.sortedEfforts.map { effort in
                ModelSelectorReasoningChoice(
                    id: effort,
                    title: effort.capitalized,
                    isSelected: selection.effort == effort
                ) {
                    onModelChange?(AntigravityCLIRuntime.fullModelID(
                        base: group.baseID,
                        effort: effort,
                        groups: groups
                    ))
                }
            }
        }

        guard let options = reasoningEffortOptions, !options.isEmpty else { return [] }
        // `nil` is the supported way to say "let the provider decide"; without
        // this entry a task that has ever been given an explicit effort can
        // never be handed back.
        let providerDefault = ModelSelectorReasoningChoice(
            id: "default",
            title: "Default",
            isSelected: reasoningEffort == nil
        ) {
            onReasoningEffortChange?(nil)
        }
        return [providerDefault] + options.map { option in
            ModelSelectorReasoningChoice(
                id: option,
                title: option.capitalized,
                isSelected: reasoningEffort == option
            ) {
                onReasoningEffortChange?(option)
            }
        }
    }

    @ViewBuilder
    private var budgetMenus: some View {
        AppMenu(name: "Budget", startsAtCurrent: true) {
            ForEach(TaskExecutionDefaults.budgetPresets, id: \.self) { preset in
                MenuChoice(RuntimeBudgetPresentation.compactLabel(for: preset), isCurrent: budget == preset) {
                    onBudgetChange?(preset)
                }
                .disabled(onBudgetChange == nil)
            }
        } label: {
            MenuFieldLabel("Budget: \(RuntimeBudgetPresentation.compactLabel(for: budget))")
        }
        .menuFieldStyle()

        AppMenu(name: "Enforcement", startsAtCurrent: true) {
            ForEach(BudgetEnforcementMode.allCases) { mode in
                MenuChoice(mode.label, isCurrent: budgetEnforcementMode == mode) {
                    budgetEnforcementModeRaw = mode.rawValue
                }
                .help(mode.helpText)
            }
        } label: {
            MenuFieldLabel("Enforcement: \(budgetEnforcementSummary)")
        }
        .menuFieldStyle()
    }

    private func runtimeBlockedReason(for runtime: AgentRuntimeID) -> String? {
        guard let snapshot = currentRuntimeEligibilitySnapshot else { return nil }
        let candidate = snapshot.candidates[runtime]
        return ModelSelectorPresentation.compatibilityBlockReason(
            isScored: candidate != nil,
            isEligible: candidate?.isEligible == true,
            blockingReason: candidate?.blockingReason
        )
    }

    private var runtimePillColor: Color {
        switch taskStatus {
        case .some(.failed), .some(.budgetExceeded):
            return Stanford.failed
        case .some(.pendingUser):
            return Stanford.poppy
        default:
            // The chip is a control: it opens the provider and model selector,
            // so it wears the interactive accent. Grey read as disabled.
            return Stanford.workspaceAccent
        }
    }

    private var runtimePillBackground: Color {
        Color.primary.opacity(Stanford.fillSoft)
    }

    private var runtimePillStroke: Color {
        switch taskStatus {
        case .some(.failed), .some(.budgetExceeded), .some(.pendingUser):
            return runtimePillColor.opacity(Stanford.strokeActive)
        default:
            return .clear
        }
    }

    private enum RuntimeStatusLabelStyle {
        case full
        case medium
        case iconOnly
    }

    private func runtimeStatusLabel(style: RuntimeStatusLabelStyle) -> some View {
        HStack(spacing: 6) {
            // The provider's own mark, so the chip says which runtime is
            // selected before its text is read. Never a spinner: the send
            // button already shows one while a run starts, and two read as
            // two separate things loading. A pending compatibility check is
            // still in the chip's tooltip and the selector's detail pane.
            ModelSelectorProviderIcon(
                runtime: resolvedRuntime,
                pointSize: ComposerToolbarPresentation.chipIconSize + 1
            )
            .frame(width: 13, height: 13)

            switch style {
            case .full:
                Text(runtimeStatusText(includeRuntime: true))
                    .font(Stanford.chatMeta(ComposerToolbarPresentation.chipFontSize))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: 260, alignment: .trailing)
            case .medium:
                Text(runtimeStatusText(includeRuntime: false))
                    .font(Stanford.chatMeta(ComposerToolbarPresentation.chipFontSize))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: 180, alignment: .trailing)
            case .iconOnly:
                EmptyView()
            }

            // Neutral, in the chip's own colour: it repeats the user's label
            // for the runtime this message goes to, it is not a safety verdict.
            if selectedRuntimeApprovesSensitiveData {
                Image(systemName: "checkmark.shield")
                    .font(Stanford.ui(ComposerToolbarPresentation.chipIconSize))
                    .accessibilityHidden(true)
            }

            if style != .iconOnly {
                Image(systemName: "chevron.up.chevron.down")
                    .font(Stanford.ui(8, weight: .semibold))
                    .opacity(0.6)
            }
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    // MARK: - Permission Controls

    private var permissionModeButton: some View {
        permissionModeButton(compact: false)
    }

    private func permissionModeButton(compact: Bool) -> some View {
        AppMenu(name: "Agent Policy", startsAtCurrent: true) {
            ForEach(AgentPolicyLevel.primaryCases) { level in
                policyChoice(level)
            }

            MenuDivider()

            Button {
                isPolicySheetPresented = true
            } label: {
                Label("Policy details...", systemImage: "checkmark.shield")
            }
        } label: {
            permissionModeLabel(compact: compact)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .buttonStyle(.plain)
        .help(ComposerToolbarPresentation.permissionModeHelp(for: currentPolicyLevel))
        .accessibilityIdentifier("SecurityGate")
        .accessibilityLabel("Agent Policy")
        .accessibilityValue(ComposerToolbarPresentation.permissionModeLabel(for: currentPolicyLevel))
    }

    /// "Ask — asks before changes": the name, and what it means under it.
    private func policyChoice(_ level: AgentPolicyLevel) -> some View {
        let words = level.menuTitle.components(separatedBy: " — ")
        return MenuChoice(
            words[0], detail: words.count > 1 ? words[1].prefix(1).uppercased() + words[1].dropFirst() : nil,
            systemImage: level.symbolName, isCurrent: currentPolicyLevel.userFacingLevel == level
        ) { setPolicyLevel(level) }
    }

    private func permissionModeLabel(compact: Bool) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 6) {
                Image(systemName: currentPolicyLevel.userFacingLevel.symbolName)
                    .font(Stanford.ui(ComposerToolbarPresentation.permissionIconSize))
                Text(ComposerToolbarPresentation.permissionModeLabel(for: currentPolicyLevel))
                    .font(Stanford.chatMeta(ComposerToolbarPresentation.permissionFontSize))
                    .fixedSize(horizontal: true, vertical: false)
                Image(systemName: "chevron.down")
                    .font(Stanford.ui(9))
            }
        }
        .foregroundStyle(policyColor(currentPolicyLevel.userFacingLevel))
        .padding(.horizontal, compact ? 8 : ComposerToolbarPresentation.permissionHorizontalPadding)
        .padding(.vertical, ComposerToolbarPresentation.chipVerticalPadding)
    }

    private var currentPolicyLevel: AgentPolicyLevel {
        skipPermissions ? .autonomous : AgentPolicyLevel.normalized(policyLevelRaw)
    }

    private func setPolicyLevel(_ level: AgentPolicyLevel) {
        policyLevelRaw = level.rawValue
        skipPermissions = level == .autonomous
        onPolicyLevelChange?(level)
    }

    private func policyColor(_ level: AgentPolicyLevel) -> Color {
        switch level {
        case .locked: Stanford.cardinalRed
        case .review: Stanford.paloAltoGreen
        case .build: Stanford.interactive
        case .network: Stanford.sky
        case .autonomous: Stanford.interactive
        case .custom: Stanford.plum
        }
    }

    private var composerMenuCapabilities: [Skill] {
        WorkspaceCapabilities.composerMenuSkills(offered: availableSkills, workspace: workspace, pinned: skills)
    }

    private var capabilitiesMenuTitle: String {
        if skills.isEmpty { return "Task capabilities" }
        return skills.count == 1 ? "1 task capability active" : "\(skills.count) task capabilities active"
    }

    private var remoteMachinesTitle: String {
        let readyCount = sshConnections.filter { $0.lastTestResult == true }.count
        if readyCount > 0 {
            return readyCount == 1 ? "1 remote ready" : "\(readyCount) remotes ready"
        }
        return sshConnections.count == 1 ? "1 remote configured" : "\(sshConnections.count) remotes configured"
    }

    // MARK: - Submit Area

    @ViewBuilder
    private var submitArea: some View {
        if isRunning {
            if let onStop {
                Button {
                    onStop()
                } label: {
                    Image(systemName: "stop.fill")
                        .font(Stanford.ui(ComposerToolbarPresentation.submitIconSize, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(
                            width: ComposerToolbarPresentation.submitButtonSize,
                            height: ComposerToolbarPresentation.submitButtonSize
                        )
                        .background(Circle().fill(Stanford.cardinalRed))
                }
                .buttonStyle(.plain)
                .help("Stop task")
                .pageShortcut(.escape, modifiers: [])
            } else {
                ProgressView()
                    .controlSize(.small)
            }
        } else if let submitTitle {
            Button {
                onSend()
            } label: {
                Image(systemName: submitSymbolName)
                    .font(Stanford.ui(ComposerToolbarPresentation.submitIconSize, weight: .semibold))
                    .foregroundStyle(canSubmit ? submitGlyph : Color.primary.opacity(0.38))
                    .frame(
                        width: ComposerToolbarPresentation.submitButtonSize,
                        height: ComposerToolbarPresentation.submitButtonSize
                    )
                    .background(
                        Circle()
                            .fill(canSubmit ? submitFill : Color.primary.opacity(0.065))
                    )
                    .overlay(
                        Circle()
                            .stroke(canSubmit ? submitFill.opacity(0) : Stanford.borderRest, lineWidth: 1)
                    )
            }
            .buttonStyle(.plain)
            .disabled(!canSubmit)
            .pageShortcut(.return)
            .help(submitHelp(fallback: submitTitle))
            .accessibilityIdentifier("ComposerSubmitButton")
            .accessibilityLabel(submitTitle)
        } else {
            Button {
                onSend()
            } label: {
                Image(systemName: submitSymbolName)
                    .font(Stanford.ui(ComposerToolbarPresentation.submitIconSize, weight: .semibold))
                    .foregroundStyle(canSubmit ? submitGlyph : Color.primary.opacity(0.38))
                    .frame(
                        width: ComposerToolbarPresentation.submitButtonSize,
                        height: ComposerToolbarPresentation.submitButtonSize
                    )
                    .background(
                        Circle()
                            .fill(canSubmit ? submitFill : Color.primary.opacity(0.065))
                    )
                    .overlay(
                        Circle()
                            .stroke(canSubmit ? submitFill.opacity(0) : Stanford.borderRest, lineWidth: 1)
                    )
            }
            .buttonStyle(.plain)
            .disabled(!canSubmit)
            .pageShortcut(.return)
            .help(submitHelp(fallback: "Send"))
            .accessibilityIdentifier("ComposerSubmitButton")
            .accessibilityLabel("Send")
        }
    }

    // MARK: - Helpers

    private var submitSymbolName: String {
        submitIcon == "arrow.up.circle.fill" ? "arrow.up" : submitIcon
    }

    private func modelPresentation(
        _ model: String,
        runtime: AgentRuntimeID
    ) -> RuntimeModelMenuOptionPresentation {
        RuntimeModelMenuOptionPresentation(
            model: model,
            runtime: runtime,
            cache: runtimeModelCache
        )
    }

    private func modelDisplayName(_ model: String) -> String {
        modelPresentation(model, runtime: resolvedRuntime).compactTitle
    }

    private func runtimeModels(for runtime: AgentRuntimeID) -> [String] {
        RuntimeModelAvailability.models(
            for: runtime,
            cache: runtimeModelCache
        )
    }

    /// Antigravity's model list re-grouped into base models + reasoning
    /// efforts for display, mirroring the other providers' Model/Effort
    /// split even though `agy` has no separate `--effort` at launch time —
    /// see `AntigravityCLIRuntime.AntigravityModelGroup`.
    private var antigravityModelGroups: [AntigravityCLIRuntime.AntigravityModelGroup] {
        let options = runtimeModels(for: .antigravityCLI).map { id in
            AntigravityCLIRuntime.AntigravityModelOption(
                id: id,
                displayName: RuntimeModelAvailability.displayName(for: id, runtime: .antigravityCLI, cache: runtimeModelCache)
            )
        }
        return AntigravityCLIRuntime.groupModelOptions(options)
    }

    private var runtimeModelCache: RuntimeModelAvailabilityCache {
        runtimeSettingsSnapshot.runtimeModelCache
    }

    /// Nil when this runtime has no reasoning-effort knob at all, or the
    /// selected model reports no per-model options.
    private var reasoningEffortOptions: [String]? {
        guard AgentRuntimeAdapterRegistry.descriptor(for: resolvedRuntime).supportsReasoningEffort else {
            return nil
        }
        return RuntimeModelAvailability.supportedReasoningEfforts(
            for: model,
            runtime: resolvedRuntime,
            cache: runtimeModelCache
        )
    }

    private var runtimeSettingsSnapshot: RuntimeSettingsSnapshot {
        RuntimeSettingsSnapshotStore.runtimeSnapshot(
            defaultRuntimeID: runtimeID,
            defaultModel: model,
            defaultBudget: budget,
            skipPermissions: skipPermissions,
            defaultPolicyLevelRaw: policyLevelRaw,
            cachedClaudeModelsJSON: claudeAvailableModels,
            cachedCopilotModelsJSON: copilotAvailableModels,
            runtimeModelCacheRevision: runtimeModelCacheRevision,
            providerSnapshot: RuntimeSettingsSnapshotStore.providerSnapshot()
        )
    }

    private func shortModelDisplayName(_ model: String) -> String {
        var compact = modelPresentation(model, runtime: resolvedRuntime).compactTitle
        if resolvedRuntime == .claudeCode, compact.hasPrefix("Claude ") {
            compact.removeFirst("Claude ".count)
        }
        return compact
    }

    private var resolvedRuntime: AgentRuntimeID {
        AgentRuntimeAdapterRegistry.registeredRuntime(rawValue: runtimeID)
    }

    private var canSubmit: Bool {
        RuntimeEligibilitySubmissionPolicy.canExecute(
            hasInput: hasInput,
            runtime: submissionRuntime,
            readinessStates: runtimeReadinessStates,
            previewState: runtimeEligibilityPreviewState,
            signature: runtimeEligibilityPreviewSignature
        )
    }

    private var displayedRuntime: AgentRuntimeID? {
        guard !runtimeReadinessStates.isEmpty else { return nil }
        return resolvedRuntime
    }

    /// The runtime this message is submitted to, which a worker role profile can
    /// make differ from the selected provider. PHI approval applies to it.
    private var sensitiveDataRuntime: AgentRuntimeID {
        submissionRuntimeID.map { AgentRuntimeAdapterRegistry.registeredRuntime(rawValue: $0) }
            ?? resolvedRuntime
    }

    private var selectedRuntimeApprovesSensitiveData: Bool {
        RuntimeProviderSettingsStore.isSensitiveDataApproved(for: sensitiveDataRuntime)
    }

    private var runtimeStatusHelp: String {
        let help = runtimeReadinessHelp
        guard selectedRuntimeApprovesSensitiveData else { return help }
        return "\(help)\n\(ModelSelectorPresentation.sensitiveDataStatus(approved: true))."
    }

    private var runtimeReadinessHelp: String {
        if runtimeReadinessStates.isEmpty {
            return "Checking provider readiness"
        }
        if !hasInput {
            return selectedProviderReadinessHelp
        }
        if compatibilityIsUnavailable {
            return "Compatibility could not be evaluated. Edit the request to retry."
        }
        if compatibilityIsPending {
            return "Checking compatibility for this turn"
        }
        guard currentRuntimeEligibilitySnapshot != nil else {
            return "Compatibility has not been evaluated for this request."
        }
        if let reason = selectedRuntimeBlockReason {
            return [reason, selectedRuntimeRemediation].compactMap { $0 }.joined(separator: " ")
        }
        guard let displayedRuntime else {
            return "No ready provider. Finish CLI setup before running a task."
        }
        guard runtimeReadinessStates[displayedRuntime]?.allowsTaskLaunch == true else {
            return "\(displayedRuntime.displayName) needs setup before it can run this turn."
        }
        return RuntimeBudgetPresentation.runtimeStatusHelp(
            runtimeName: displayedRuntime.displayName,
            modelName: modelDisplayName(model),
            budget: budget,
            enforcementLabel: budgetEnforcementMode.label
        )
    }

    private func runtimeStatusText(includeRuntime: Bool) -> String {
        if runtimeReadinessStates.isEmpty {
            return "Checking provider"
        }
        guard let displayedRuntime else {
            return "Provider setup needed"
        }
        if !hasInput {
            return selectedProviderStatusText(
                displayedRuntime,
                includeRuntime: includeRuntime
            )
        }
        if compatibilityIsUnavailable {
            return "Compatibility unavailable"
        }
        // A re-check keeps the previous verdict on the pill (the spinner is
        // the cue); only a first check has nothing better to say.
        if compatibilityIsPending, displayedEligibilitySnapshot == nil {
            return "Checking compatibility"
        }
        guard displayedEligibilitySnapshot != nil else {
            return "Compatibility not checked"
        }
        if selectedRuntimeBlockReason != nil {
            return "\(shortRuntimeName(displayedRuntime)) not compatible"
        }
        guard runtimeReadinessStates[displayedRuntime]?.allowsTaskLaunch == true else {
            return "\(shortRuntimeName(displayedRuntime)) needs setup"
        }
        let modelPart = displayedRuntime == resolvedRuntime ? shortModelDisplayName(model) : "Ready"
        return RuntimeBudgetPresentation.runtimeStatusText(
            runtimeName: shortRuntimeName(displayedRuntime),
            modelName: modelPart,
            budget: budget,
            includeRuntime: includeRuntime
        )
    }

    private var selectedRuntimeBlockReason: String? {
        guard let candidate = submissionRuntimeCandidate,
              !candidate.isEligible else {
            return nil
        }
        return candidate.blockingReason ?? "Not compatible with this turn."
    }

    private var selectedRuntimeRemediation: String? {
        if currentRuntimeEligibilitySnapshot?.requestedRuntime == submissionRuntime {
            return currentRuntimeEligibilitySnapshot?.launchBlock?.remediation
        }
        return submissionRuntimeCandidate?.policyDiagnostics.first {
            $0.severity == .blocked
        }?.remediation
    }

    private var compatibleSuggestedRuntime: AgentRuntimeID? {
        guard selectedRuntimeBlockReason != nil,
              let suggestedRuntime = currentRuntimeEligibilitySnapshot?.suggestedRuntime,
              suggestedRuntime != submissionRuntime,
              runtimeIsSelectable(suggestedRuntime) else {
            return nil
        }
        return suggestedRuntime
    }

    private func runtimeIsSelectable(_ runtime: AgentRuntimeID) -> Bool {
        guard runtimeReadinessStates[runtime]?.allowsTaskLaunch == true else { return false }
        guard let snapshot = currentRuntimeEligibilitySnapshot else { return true }
        return snapshot.candidates[runtime]?.isEligible == true
    }

    private func submitHelp(fallback: String) -> String {
        if compatibilityIsUnavailable {
            return "Compatibility could not be evaluated. Edit the request to retry."
        }
        if compatibilityIsPending {
            return "Wait for ASTRA to finish checking this turn's runtime contract."
        }
        guard currentRuntimeEligibilitySnapshot != nil else {
            return "Compatibility has not been evaluated for this request."
        }
        guard let reason = selectedRuntimeBlockReason else { return fallback }
        return [reason, selectedRuntimeRemediation].compactMap { $0 }.joined(separator: " ")
    }

    private var currentRuntimeEligibilitySnapshot: TaskRuntimeEligibilitySnapshot? {
        runtimeEligibilityPreviewState.currentSnapshot(
            for: runtimeEligibilityPreviewSignature
        )
    }

    /// What the pill describes: the exact verdict when there is one, else the
    /// verdict a running re-check supersedes. Never consulted for `canSubmit`,
    /// which stays on the signature-exact snapshot.
    private var displayedEligibilitySnapshot: TaskRuntimeEligibilitySnapshot? {
        currentRuntimeEligibilitySnapshot
            ?? (compatibilityIsPending ? runtimeEligibilityPreviewState.lastResolvedSnapshot : nil)
    }

    private var compatibilityIsUnavailable: Bool {
        hasInput && runtimeEligibilityPreviewState.isUnavailable(
            for: runtimeEligibilityPreviewSignature
        )
    }

    private var compatibilityIsPending: Bool {
        hasInput && runtimeEligibilityPreviewState.isPending(
            for: runtimeEligibilityPreviewSignature
        )
    }

    private var submissionRuntime: AgentRuntimeID {
        resolvedRuntime
    }

    private var submissionRuntimeCandidate: TaskRuntimeAdmissionCandidate? {
        guard let snapshot = displayedEligibilitySnapshot else { return nil }
        return snapshot.candidates[resolvedRuntime]
    }

    private var selectedProviderReadinessHelp: String {
        guard runtimeReadinessStates[resolvedRuntime]?.allowsTaskLaunch == true else {
            return "\(resolvedRuntime.displayName) needs setup before it can run a request."
        }
        return "Enter a request to check which providers can execute it."
    }

    private func selectedProviderStatusText(
        _ runtime: AgentRuntimeID,
        includeRuntime: Bool
    ) -> String {
        guard runtimeReadinessStates[runtime]?.allowsTaskLaunch == true else {
            return "\(shortRuntimeName(runtime)) needs setup"
        }
        return includeRuntime
            ? "\(shortRuntimeName(runtime)) · \(shortModelDisplayName(model))"
            : shortModelDisplayName(model)
    }

    private func shortRuntimeName(_ runtime: AgentRuntimeID) -> String {
        switch runtime {
        case .claudeCode: "Claude"
        case .copilotCLI: "Copilot"
        case .antigravityCLI: "Antigravity"
        case .codexCLI: "Codex"
        case .cursorCLI: "Cursor"
        case .openCodeCLI: "OpenCode"
        default: runtime.displayName
        }
    }

    private func taskStatusPresentation(for status: TaskStatus) -> ComposerTaskStatusPresentation? {
        let review = TaskPresentationState.reviewPresentation(status: status, isClosed: false)
        guard let label = review.composerLabel,
              let icon = review.composerIcon,
              let help = review.composerHelp else { return nil }
        return ComposerTaskStatusPresentation(
            label: label,
            icon: icon,
            color: composerTaskStatusColor(for: review.tone),
            help: help
        )
    }

    private func composerTaskStatusColor(for tone: TaskReviewTone) -> Color {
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

    private var budgetEnforcementMode: BudgetEnforcementMode {
        BudgetEnforcementMode(rawValue: budgetEnforcementModeRaw) ?? TaskExecutionDefaults.budgetEnforcementMode
    }

    private var budgetEnforcementSummary: String {
        switch budgetEnforcementMode {
        case .hardStop: "Stop"
        case .warning: "Warn"
        }
    }

    private var budgetEnforcementIcon: String {
        switch budgetEnforcementMode {
        case .hardStop: "hand.raised.fill"
        case .warning: "exclamationmark.triangle"
        }
    }
}


/// The bordered square around the composer's add glyph, which it centres.
private struct ComposerAddButtonStyle: ButtonStyle {
    let isHovered: Bool

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(
            cornerRadius: ComposerToolbarPresentation.addButtonCornerRadius,
            style: .continuous
        )
        return configuration.label
            .foregroundStyle(isHovered ? Stanford.black : Stanford.coolGrey)
            .frame(
                width: ComposerToolbarPresentation.addButtonFrameSize,
                height: ComposerToolbarPresentation.addButtonFrameSize
            )
            .overlay(
                shape.stroke(
                    isHovered ? Color.primary.opacity(Stanford.strokeActive) : .clear,
                    lineWidth: 1
                )
            )
            .contentShape(shape)
            .animation(.easeInOut(duration: 0.15), value: isHovered)
    }
}
