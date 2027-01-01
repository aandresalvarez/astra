import SwiftUI
import ASTRACore
import ASTRAModels

struct NewWorkspaceSheet: View {
    @Binding var draft: NewWorkspaceDraft
    let rootPath: String
    /// The other workspaces, for the field "Letters and color". Nil hides it.
    var tileNeighbors: [Workspace]?
    let onCancel: () -> Void
    let onCreate: () -> Void

    @State private var validationIssues: [String] = []
    @State private var validationWarnings: [String] = []
    @State private var isShowingValidationWarning = false

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            header
            ScrollView {
                WorkspaceSetupForm(
                    draft: $draft,
                    rootPath: rootPath,
                    mode: .standard,
                    tileNeighbors: tileNeighbors,
                    validationIssues: $validationIssues,
                    validationWarnings: $validationWarnings,
                    onSubmit: {
                        if canCreate {
                            attemptCreate()
                        }
                    }
                )
            }
            .scrollIndicators(.visible)
            footer
        }
        .padding(24)
        .frame(width: 620)
        .frame(maxHeight: 760)
        .background(Stanford.panelBackground)
        .alert("Create with unvalidated capabilities?", isPresented: $isShowingValidationWarning) {
            Button("Continue Anyway") {
                onCreate()
            }
            Button("Back", role: .cancel) {}
        } message: {
            Text(validationWarnings.prefix(3).joined(separator: "\n"))
        }
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 14) {
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Stanford.lagunita.opacity(0.12))
                Image(systemName: "folder.badge.plus")
                    .font(Stanford.ui(20, weight: .semibold))
                    .foregroundStyle(Stanford.lagunita)
            }
            .frame(width: 42, height: 42)

            VStack(alignment: .leading, spacing: 5) {
                Text("New Workspace")
                    .font(Stanford.heading(22))
                    .foregroundStyle(Stanford.black)

                Text(WorkspaceSetupFormMode.standard.presentation.headerSubtitle)
                    .font(Stanford.body(14))
                    .foregroundStyle(Stanford.coolGrey)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var canCreate: Bool {
        !draft.trimmedName.isEmpty && validationIssues.isEmpty
    }

    private var footer: some View {
        HStack {
            if let firstIssue = validationIssues.first {
                Label(firstIssue, systemImage: "exclamationmark.triangle.fill")
                    .font(Stanford.caption(11))
                    .foregroundStyle(Stanford.poppy)
                    .lineLimit(1)
                    .truncationMode(.tail)
            } else if let firstWarning = validationWarnings.first {
                Label(firstWarning, systemImage: "exclamationmark.triangle.fill")
                    .font(Stanford.caption(11))
                    .foregroundStyle(Stanford.poppy)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }

            Spacer()

            Button("Cancel", action: onCancel)
                .buttonStyle(StanfordButtonStyle(isPrimary: false))
                .keyboardShortcut(.cancelAction)

            Button("Create", action: attemptCreate)
                .buttonStyle(StanfordButtonStyle())
                .keyboardShortcut(.defaultAction)
                .disabled(!canCreate)
                .opacity(canCreate ? 1 : 0.45)
        }
    }

    private func attemptCreate() {
        guard canCreate else { return }
        if validationWarnings.isEmpty {
            onCreate()
        } else {
            isShowingValidationWarning = true
        }
    }
}

/// The rows, status texts and prerequisite checks of the setup form. Its state,
/// body and connection test stay in `ContentView.swift`, where the source guards
/// for the credential sweep and the trace ID read them.
extension WorkspaceSetupForm {
    var availableCapabilityShortcut: some View {
        // `.top` (not `.firstTextBaseline`): a baseline-aligned HStack that can hold selectable
        // `Text` live-locks SwiftUI's layout engine. Keep `.top`. See MarkdownTextView in TaskMainView.
        HStack(alignment: .top, spacing: 7) {
            Image(systemName: "wand.and.stars")
                .font(Stanford.ui(10, weight: .medium))
                .foregroundStyle(Stanford.lagunita)
                .frame(width: 14)
            Text(availableCapabilityShortcutText)
                .font(Stanford.caption(11))
                .foregroundStyle(Stanford.coolGrey)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer()
            Button("Select available") {
                selectAvailableCapabilities()
            }
            .font(Stanford.caption(11))
            .buttonStyle(.borderless)
            .tint(Stanford.lagunita)
            .disabled(!hasAvailableCapabilityDefaults)
        }
        .padding(.horizontal, 2)
        .padding(.top, 1)
    }

    func workspaceCapabilityRow(_ option: OnboardingCapabilityOption) -> some View {
        let packageID = option.packageID
        let isSelected = packageID.map { draft.selectedCapabilityIDs.contains($0) } ?? false

        return VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 10) {
                Image(systemName: option.icon)
                    .font(Stanford.ui(14, weight: .semibold))
                    .foregroundStyle(isSelected ? Stanford.lagunita : Stanford.coolGrey)
                    .frame(width: 24)

                VStack(alignment: .leading, spacing: 2) {
                    Text(option.title)
                        .font(Stanford.body(13).weight(.medium))
                        .foregroundStyle(Stanford.black)
                    Text(capabilityOutcomeSubtitle(for: option))
                        .font(Stanford.caption(11))
                        .foregroundStyle(Stanford.coolGrey)
                        .lineLimit(1)
                }

                Spacer()

                if let packageID {
                    Text(capabilityStatusText(for: packageID))
                        .font(Stanford.caption(10).weight(.semibold))
                        .foregroundStyle(capabilityStatusColor(for: packageID))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(capabilityStatusColor(for: packageID).opacity(0.1))
                        .clipShape(Capsule())

                    Toggle("", isOn: capabilityBinding(for: packageID))
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .tint(Stanford.lagunita)
                        .accessibilityLabel(option.title)
                }
            }

            if let packageID, isSelected {
                capabilitySetupFields(for: packageID)
                if let issue = capabilityIssue(for: packageID) {
                    capabilityInlineMessage(
                        icon: "exclamationmark.triangle.fill",
                        message: issue,
                        tint: Stanford.poppy
                    )
                }
                capabilityValidationControls(for: packageID)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 10)
        .background(isSelected ? Stanford.lagunita.opacity(0.08) : Stanford.fog.opacity(0.45))
        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .stroke(isSelected ? Stanford.lagunita.opacity(Stanford.strokeActive) : Stanford.borderSubtle, lineWidth: 1)
        )
    }

    @ViewBuilder
    private func capabilitySetupFields(for packageID: String) -> some View {
        switch packageID {
        case OnboardingCapabilitySetup.jiraPackageID:
            VStack(alignment: .leading, spacing: 8) {
                capabilityTextField("Base URL", prompt: "https://company.atlassian.net", text: $draft.capabilityConfiguration.jiraBaseURL)
                capabilityTextField("Email", prompt: "you@example.com", text: $draft.capabilityConfiguration.jiraEmail)
                capabilitySecretField("API token", prompt: "Stored in Keychain", text: $draft.capabilityConfiguration.jiraAPIToken)
                capabilityTextField("Project keys", prompt: "ENG, OPS", text: $draft.capabilityConfiguration.jiraProjects)
            }
        case OnboardingCapabilitySetup.githubPackageID:
            capabilityPrerequisitesView(
                for: packageID,
                readyMessage: "Uses the authenticated gh CLI from the environment check."
            )
        case OnboardingCapabilitySetup.gcloudPackageID:
            VStack(alignment: .leading, spacing: 8) {
                capabilityPrerequisitesView(
                    for: packageID,
                    readyMessage: "gcloud is installed and authenticated."
                )

                HStack {
                    Text("Project defaults")
                        .font(Stanford.caption(10).weight(.semibold))
                        .foregroundStyle(Stanford.coolGrey)
                        .textCase(.uppercase)
                    Spacer()
                    if hasVertexDefaults {
                        Button("Use Vertex Settings") {
                            applyCapabilityDefaults()
                        }
                        .font(Stanford.caption(11))
                    }
                }
                capabilityTextField("GCP project", prompt: "my-gcp-project", text: $draft.capabilityConfiguration.gcpProject)
                capabilityTextField("Region", prompt: OnboardingCapabilityConfiguration.defaultGCPRegion, text: $draft.capabilityConfiguration.gcpRegion)
            }
        case OnboardingCapabilitySetup.redcapPackageID:
            VStack(alignment: .leading, spacing: 8) {
                capabilityTextField("API URL", prompt: OnboardingCapabilityConfiguration.defaultRedcapAPIURL, text: $draft.capabilityConfiguration.redcapAPIURL)
                capabilitySecretField("API token", prompt: "Stored in Keychain", text: $draft.capabilityConfiguration.redcapAPIToken)
            }
        default:
            EmptyView()
        }
    }

    private func capabilityInlineMessage(icon: String, message: String, tint: Color) -> some View {
        HStack(alignment: .top, spacing: 7) {
            Image(systemName: icon)
                .font(Stanford.ui(11, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 14)
                .padding(.top, 1)
            Text(message)
                .font(Stanford.caption(11))
                .foregroundStyle(Stanford.coolGrey)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 4)
    }

    private func capabilityValidationControls(for packageID: String) -> some View {
        let state = capabilityValidationState(for: packageID)
        let blocked = capabilityIssue(for: packageID) != nil
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Button {
                    Task { await validateCapability(packageID) }
                } label: {
                    HStack(spacing: 6) {
                        if case .checking = state {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Image(systemName: "checkmark.shield")
                        }
                        Text(state == .checking ? "Testing" : "Test Connection")
                    }
                }
                .font(Stanford.caption(11).weight(.semibold))
                .disabled(blocked || state == .checking)
                .help(blocked ? "Complete setup fields before testing this capability." : "Run the checks ASTRA uses before task execution.")

                Text(capabilityValidationSummary(for: packageID))
                    .font(Stanford.caption(11))
                    .foregroundStyle(capabilityValidationColor(for: packageID))
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 0)
            }

            if let message = capabilityValidationDetail(for: packageID), !blocked {
                capabilityInlineMessage(
                    icon: capabilityValidationIcon(for: packageID),
                    message: message,
                    tint: capabilityValidationColor(for: packageID)
                )
            }
        }
    }

    private func capabilityOutcomeSubtitle(for option: OnboardingCapabilityOption) -> String {
        OnboardingCapabilitySetup.outcomeSubtitle(for: option)
    }

    private func capabilityReadyMessage(for packageID: String) -> String {
        switch packageID {
        case OnboardingCapabilitySetup.jiraPackageID:
            return "Ready: tasks in this workspace can use Jira."
        case OnboardingCapabilitySetup.githubPackageID:
            return "Ready: tasks in this workspace can use GitHub."
        case OnboardingCapabilitySetup.gcloudPackageID:
            return "Ready: tasks in this workspace can use Google Cloud and BigQuery."
        case OnboardingCapabilitySetup.redcapPackageID:
            return "Ready: tasks in this workspace can use REDCap."
        default:
            return "Ready: tasks in this workspace can use this capability."
        }
    }

    private func capabilityTextField(_ label: String, prompt: String, text: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label)
                .font(Stanford.caption(10).weight(.semibold))
                .foregroundStyle(Stanford.coolGrey)
                .textCase(.uppercase)
            TextField(prompt, text: text)
                .textFieldStyle(.roundedBorder)
                .font(Stanford.ui(12))
        }
    }

    private func capabilitySecretField(_ label: String, prompt: String, text: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label)
                .font(Stanford.caption(10).weight(.semibold))
                .foregroundStyle(Stanford.coolGrey)
                .textCase(.uppercase)
            SecretEntryField(prompt, text: text)
                .font(Stanford.ui(12))
        }
    }

    var selectedCapabilitySummary: String {
        let names = OnboardingCapabilitySetup.selectedDisplayNames(from: draft.selectedCapabilityIDs)
        if names.isEmpty {
            return presentation.capabilitiesSummary
        }
        let label = names.count == 1 ? "1 selected" : "\(names.count) selected"
        return "\(label): \(names.joined(separator: ", "))"
    }

    private var capabilityIssues: [String] {
        draft.capabilitySetupIssues(githubCLIReady: true)
    }

    private var capabilityWarnings: [String] {
        OnboardingCapabilitySetup.configurableOptions.compactMap { option -> String? in
            guard let packageID = option.packageID,
                  draft.selectedCapabilityIDs.contains(packageID),
                  configurationIssue(for: packageID) == nil else {
                return nil
            }

            if let issue = capabilityPrerequisiteIssue(for: packageID) {
                return "\(option.title): \(issue)"
            }

            switch capabilityValidationState(for: packageID) {
            case .ready:
                return nil
            case .checking:
                return "\(option.title): connection test is still running"
            case .failed(let message):
                return "\(option.title): \(message)"
            case .unchecked:
                return "\(option.title): connection has not been tested"
            }
        }
    }

    func refreshValidationIssues() {
        validationIssues = capabilityIssues
        validationWarnings = capabilityWarnings
    }

    private func configurationIssue(for packageID: String) -> String? {
        guard draft.selectedCapabilityIDs.contains(packageID) else { return nil }
        // Usable, not verified: an authenticated `gh` in a folder with no GitHub remote
        // probes as `.unverified`, which is the normal state during workspace setup and
        // must not be reported back as "Authenticated gh CLI" still missing.
        let githubReady = capabilityPrerequisitesUsable(for: OnboardingCapabilitySetup.githubPackageID)
        return draft.capabilityConfiguration
            .missingRequirements(for: packageID, githubCLIReady: githubReady)
            .first
    }

    func capabilityIssue(for packageID: String) -> String? {
        if let configurationIssue = configurationIssue(for: packageID) {
            return configurationIssue
        }
        return nil
    }

    private func capabilityIsReady(for packageID: String) -> Bool {
        guard draft.selectedCapabilityIDs.contains(packageID),
              capabilityIssue(for: packageID) == nil,
              capabilityPrerequisiteIssue(for: packageID) == nil,
              case .ready = capabilityValidationState(for: packageID) else {
            return false
        }
        return true
    }

    private var isGitHubHealthy: Bool {
        capabilityPrerequisitesUsable(for: OnboardingCapabilitySetup.githubPackageID)
    }

    private var hasVertexDefaults: Bool {
        !claudeVertexProjectID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !claudeVertexRegion.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var availableCapabilityNames: [String] {
        var names: [String] = []
        if isGitHubHealthy {
            names.append("GitHub")
        }
        if hasVertexDefaults && capabilityPrerequisitesReady(for: OnboardingCapabilitySetup.gcloudPackageID) {
            names.append("Google Cloud")
        }
        return names
    }

    var hasAvailableCapabilityDefaults: Bool {
        !availableCapabilityNames.isEmpty
    }

    private var availableCapabilityShortcutText: String {
        let names = availableCapabilityNames
        let prefix = names.count == 1 ? "1 available now" : "\(names.count) available now"
        return "\(prefix): \(names.joined(separator: ", "))"
    }

    private func capabilityStatusText(for packageID: String) -> String {
        if draft.selectedCapabilityIDs.contains(packageID) {
            if capabilityIssue(for: packageID) != nil { return "Setup needed" }
            if let (prerequisite, status) = firstUnreadyPrerequisite(for: packageID) {
                return CapabilityPrerequisitePresentation.label(prerequisite, status: status)
            }
            switch capabilityValidationState(for: packageID) {
            case .unchecked:
                return "Unchecked"
            case .checking:
                return "Checking"
            case .ready:
                return "Ready"
            case .failed:
                return "Error"
            }
        }

        switch packageID {
        case OnboardingCapabilitySetup.githubPackageID:
            if isProbingCapability(packageID) { return "Checking" }
            return isGitHubHealthy ? "Available" : "Setup needed"
        case OnboardingCapabilitySetup.gcloudPackageID:
            if isProbingCapability(packageID) { return "Checking" }
            let project = draft.capabilityConfiguration.gcpProject.trimmingCharacters(in: .whitespacesAndNewlines)
            if !project.isEmpty, capabilityPrerequisitesReady(for: packageID) { return "Available" }
            if hasVertexDefaults, capabilityPrerequisitesReady(for: packageID) { return "Available" }
            return "Setup needed"
        case OnboardingCapabilitySetup.jiraPackageID, OnboardingCapabilitySetup.redcapPackageID:
            return "Setup needed"
        default:
            return "Optional"
        }
    }

    private func capabilityStatusColor(for packageID: String) -> Color {
        if draft.selectedCapabilityIDs.contains(packageID) {
            if capabilityIssue(for: packageID) != nil { return Stanford.coolGrey }
            if firstUnreadyPrerequisite(for: packageID) != nil { return Stanford.poppy }
            switch capabilityValidationState(for: packageID) {
            case .ready:
                return Stanford.paloAltoGreen
            case .failed:
                return Stanford.poppy
            case .checking, .unchecked:
                return Stanford.coolGrey
            }
        }

        switch packageID {
        case OnboardingCapabilitySetup.githubPackageID:
            return Stanford.coolGrey
        case OnboardingCapabilitySetup.gcloudPackageID:
            return Stanford.coolGrey
        default:
            return Stanford.coolGrey
        }
    }

    private func capabilityBinding(for packageID: String) -> Binding<Bool> {
        Binding(
            get: { draft.selectedCapabilityIDs.contains(packageID) },
            set: { enabled in
                copiedCapabilitySetup = nil
                if enabled {
                    draft.selectedCapabilityIDs.insert(packageID)
                    capabilityValidationSignatures[packageID] = capabilityValidationSignature(for: packageID)
                    capabilityValidationStates[packageID] = .unchecked
                    if packageID == OnboardingCapabilitySetup.gcloudPackageID {
                        applyCapabilityDefaults()
                        capabilityValidationSignatures[packageID] = capabilityValidationSignature(for: packageID)
                    }
                    Task { await probeCapabilityPrerequisites(for: packageID, forceRefresh: false) }
                } else {
                    draft.selectedCapabilityIDs.remove(packageID)
                    capabilityValidationStates.removeValue(forKey: packageID)
                    capabilityValidationSignatures.removeValue(forKey: packageID)
                }
                refreshValidationIssues()
            }
        )
    }

    func applyCapabilityDefaults() {
        _ = draft.capabilityConfiguration.applyEnvironmentDefaults(
            gcpProject: claudeVertexProjectID,
            gcpRegion: claudeVertexRegion
        )
    }

    private func selectAvailableCapabilities() {
        copiedCapabilitySetup = nil
        applyCapabilityDefaults()
        if isGitHubHealthy {
            draft.selectedCapabilityIDs.insert(OnboardingCapabilitySetup.githubPackageID)
        }
        if !draft.capabilityConfiguration.gcpProject.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           capabilityPrerequisitesReady(for: OnboardingCapabilitySetup.gcloudPackageID) {
            draft.selectedCapabilityIDs.insert(OnboardingCapabilitySetup.gcloudPackageID)
        }
        syncCapabilityValidationSignatures()
        refreshValidationIssues()
    }

    func syncCapabilityValidationSignatures() {
        let selected = draft.selectedCapabilityIDs
        for packageID in selected {
            capabilityValidationSignatures[packageID] = capabilityValidationSignature(for: packageID)
            capabilityValidationStates[packageID] = capabilityValidationStates[packageID] ?? .unchecked
        }
        for packageID in Array(capabilityValidationStates.keys) where !selected.contains(packageID) {
            capabilityValidationStates.removeValue(forKey: packageID)
            capabilityValidationSignatures.removeValue(forKey: packageID)
        }
    }

    func invalidateChangedCapabilityValidations() {
        let selected = draft.selectedCapabilityIDs
        for packageID in selected {
            let signature = capabilityValidationSignature(for: packageID)
            guard capabilityValidationSignatures[packageID] != signature else { continue }
            capabilityValidationSignatures[packageID] = signature
            capabilityValidationStates[packageID] = .unchecked
        }
        for packageID in Array(capabilityValidationStates.keys) where !selected.contains(packageID) {
            capabilityValidationStates.removeValue(forKey: packageID)
            capabilityValidationSignatures.removeValue(forKey: packageID)
        }
    }

    func capabilityValidationSignature(for packageID: String) -> String {
        let config = draft.capabilityConfiguration
        switch packageID {
        case OnboardingCapabilitySetup.jiraPackageID:
            return [
                config.jiraBaseURL,
                config.jiraEmail,
                config.jiraAPIToken,
                config.jiraProjects
            ].map(trimmed).joined(separator: "|")
        case OnboardingCapabilitySetup.githubPackageID:
            return packageID
        case OnboardingCapabilitySetup.gcloudPackageID:
            return [
                config.gcpProject,
                config.gcpRegion
            ].map(trimmed).joined(separator: "|")
        case OnboardingCapabilitySetup.redcapPackageID:
            return [
                config.redcapAPIURL,
                config.redcapAPIToken
            ].map(trimmed).joined(separator: "|")
        default:
            return packageID
        }
    }

    private func capabilityValidationState(for packageID: String) -> WorkspaceCapabilityValidationState {
        capabilityValidationStates[packageID] ?? .unchecked
    }

    private func capabilityValidationSummary(for packageID: String) -> String {
        switch capabilityValidationState(for: packageID) {
        case .unchecked:
            return "Not tested yet"
        case .checking:
            return "Checking now..."
        case .ready:
            return "Connection verified"
        case .failed:
            return "Needs attention"
        }
    }

    private func capabilityValidationDetail(for packageID: String) -> String? {
        switch capabilityValidationState(for: packageID) {
        case .unchecked:
            return "Run Test Connection to verify this setup before the first task uses it."
        case .checking:
            return "ASTRA is checking this capability with a bounded timeout."
        case .ready(let message):
            return message.isEmpty ? capabilityReadyMessage(for: packageID) : message
        case .failed(let message):
            return message.isEmpty ? "Connection test failed." : message
        }
    }

    private func capabilityValidationIcon(for packageID: String) -> String {
        switch capabilityValidationState(for: packageID) {
        case .ready:
            return "checkmark.circle.fill"
        case .failed:
            return "exclamationmark.triangle.fill"
        case .checking:
            return "clock"
        case .unchecked:
            return "info.circle"
        }
    }

    private func capabilityValidationColor(for packageID: String) -> Color {
        switch capabilityValidationState(for: packageID) {
        case .ready:
            return Stanford.paloAltoGreen
        case .failed:
            return Stanford.poppy
        case .checking, .unchecked:
            return Stanford.coolGrey
        }
    }

    func validateGCloudProject() async -> WorkspaceCapabilityValidationState {
        let project = trimmed(draft.capabilityConfiguration.gcpProject)
        guard !project.isEmpty else {
            return .failed("Add a GCP project before testing.")
        }
        // Refuse a value that cannot be a project before spending a subprocess
        // on it. Without this the field's contents go straight to `gcloud` as
        // one argument, and the user is shown Google's INVALID_ARGUMENT — a
        // message about their cloud account for what is a malformed text field.
        if let reason = GCPProjectIdentifier.rejectionReason(for: project) {
            return .failed(reason)
        }
        guard let gcloudPath = healthyPrerequisitePath(for: OnboardingCapabilitySetup.gcloudPackageID, binary: "gcloud") else {
            return .failed("Google Cloud CLI path was not resolved.")
        }

        let result = await ProcessBinaryRunner().run(
            path: gcloudPath,
            args: ["projects", "describe", project, "--format=value(projectId)"],
            timeout: 10,
            environment: nil
        )
        if result.isSuccess {
            let verifiedProject = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            return .ready(verifiedProject.isEmpty
                ? "gcloud can access the configured project."
                : "gcloud can access project \(GCPProjectIdentifier.displayValue(verifiedProject)).")
        }
        // The project is interpolated through the same kind of cleanup the
        // process output already got from `runResultMessage`. It is the more
        // dangerous of the two — it is whatever is in the text field.
        return .failed(
            "gcloud could not access \(GCPProjectIdentifier.displayValue(project)): \(runResultMessage(result))"
        )
    }

    private func healthyPrerequisitePath(for packageID: String, binary: String) -> String? {
        let statuses = capabilityPreflightStatuses[packageID] ?? [:]
        for prerequisite in prerequisites(for: packageID) where prerequisite.binary == binary {
            if case .healthy(let path, _) = statuses[prerequisite.id] {
                return path
            }
        }
        return nil
    }

    private func runResultMessage(_ result: RunResult) -> String {
        let output = result.stderr.isEmpty ? result.stdout : result.stderr
        let cleaned = output
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleaned.isEmpty {
            return cleaned.count > 140 ? String(cleaned.prefix(140)) : cleaned
        }
        switch result.outcome {
        case .exited(let code):
            return "exit \(code)"
        case .timedOut:
            return "timed out after 10s"
        case .cancelled:
            return "cancelled"
        case .launchFailed(let reason):
            return reason
        }
    }

    private func trimmed(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    @ViewBuilder
    private func capabilityPrerequisitesView(for packageID: String, readyMessage: String) -> some View {
        let prerequisites = prerequisites(for: packageID)
        if !prerequisites.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Image(systemName: capabilityPrerequisiteSymbol(for: packageID))
                        .font(Stanford.ui(12))
                        .foregroundStyle(capabilityPrerequisiteColor(for: packageID))
                    Text(capabilityPrerequisiteMessage(for: packageID, readyMessage: readyMessage))
                        .font(Stanford.caption(11))
                        .foregroundStyle(Stanford.coolGrey)
                    Spacer(minLength: 8)
                    if let (prerequisite, status) = firstBlockingPrerequisite(for: packageID), GitHubRepositoryAccessRepairButton.supports(prerequisite, status: status) {
                        GitHubRepositoryAccessRepairButton(workingDirectory: rootPath) {
                            await probeCapabilityPrerequisites(for: packageID, forceRefresh: true)
                        }
                    } else if let authorizationURL = capabilityAuthorizationURL(for: packageID) {
                        Link("Authorize", destination: authorizationURL)
                            .font(Stanford.caption(11).weight(.semibold))
                    }
                    Button {
                        Task { await probeCapabilityPrerequisites(for: packageID, forceRefresh: true) }
                    } label: {
                        if isProbingCapability(packageID) {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Label("Re-check", systemImage: "arrow.clockwise")
                                .labelStyle(.titleAndIcon)
                        }
                    }
                    .font(Stanford.caption(11))
                    .disabled(isProbingCapability(packageID))
                }

                ForEach(prerequisites, id: \.id) { prerequisite in
                    if let status = prerequisiteStatus(for: prerequisite, packageID: packageID),
                       let path = status.executablePath {
                        Text("\(prerequisite.displayName): \(path)")
                            .font(Stanford.mono(10))
                            .foregroundStyle(Stanford.coolGrey)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                    }
                }
            }
        }
    }
    func probeCapabilityPrerequisites(forceRefresh: Bool) async {
        for option in OnboardingCapabilitySetup.configurableOptions {
            guard let packageID = option.packageID else { continue }
            await probeCapabilityPrerequisites(for: packageID, forceRefresh: forceRefresh)
        }
    }

    func probeCapabilityPrerequisites(for packageID: String, forceRefresh: Bool) async {
        let prerequisites = prerequisites(for: packageID)
        guard !prerequisites.isEmpty else { return }
        probingCapabilityPackageIDs.insert(packageID)
        defer { probingCapabilityPackageIDs.remove(packageID) }

        if forceRefresh {
            for binary in Set(prerequisites.map(\.binary)) {
                await preflightCache.invalidate(binary: binary)
            }
        }

        var statuses = capabilityPreflightStatuses[packageID] ?? [:]
        for prerequisite in prerequisites {
            statuses[prerequisite.id] = await preflightCache.status(for: prerequisite, workingDirectory: rootPath)
        }
        capabilityPreflightStatuses[packageID] = statuses
        refreshValidationIssues()
    }

    private func prerequisites(for packageID: String) -> [CLIPrerequisite] {
        PluginCatalog.builtInPackages.first { $0.id == packageID }?.prerequisites ?? []
    }

    private func isProbingCapability(_ packageID: String) -> Bool {
        probingCapabilityPackageIDs.contains(packageID)
    }
    private func capabilityAuthorizationURL(for packageID: String) -> URL? {
        guard let (prerequisite, status) = firstBlockingPrerequisite(for: packageID) else { return nil }
        guard !GitHubRepositoryAccessRepairButton.supports(prerequisite, status: status) else { return nil }
        if case .authorizationRequired(_, let authorizationURL) = status { return authorizationURL }
        return nil
    }

    private func capabilityPrerequisitesReady(for packageID: String) -> Bool {
        CapabilityPrerequisiteStatusSelection.allVerified(
            prerequisites(for: packageID),
            statuses: capabilityPreflightStatuses[packageID] ?? [:]
        )
    }

    private func capabilityPrerequisitesUsable(for packageID: String) -> Bool {
        CapabilityPrerequisiteStatusSelection.allUsable(
            prerequisites(for: packageID),
            statuses: capabilityPreflightStatuses[packageID] ?? [:]
        )
    }

    private func firstUnreadyPrerequisite(for packageID: String) -> (CLIPrerequisite, HealthStatus?)? {
        CapabilityPrerequisiteStatusSelection.firstUnready(prerequisites(for: packageID), statuses: capabilityPreflightStatuses[packageID] ?? [:])
    }

    private func firstBlockingPrerequisite(for packageID: String) -> (CLIPrerequisite, HealthStatus?)? {
        CapabilityPrerequisiteStatusSelection.firstBlocking(prerequisites(for: packageID), statuses: capabilityPreflightStatuses[packageID] ?? [:])
    }

    private func prerequisiteStatus(
        for prerequisite: CLIPrerequisite,
        packageID: String
    ) -> HealthStatus? {
        capabilityPreflightStatuses[packageID]?[prerequisite.id]
    }

    func capabilityPrerequisiteIssue(for packageID: String) -> String? {
        guard let (prerequisite, status) = firstBlockingPrerequisite(for: packageID) else {
            return nil
        }
        switch status {
        case .healthy, .unverified:
            return nil
        case .missingBinary:
            return "\(prerequisite.displayName) is not installed"
        case .unauthenticated(let detail):
            return "\(prerequisite.displayName) needs login (\(detail))"
        case .authorizationRequired(let detail, _):
            return "\(prerequisite.displayName) needs authorization (\(detail))"
        case .unresponsive(let detail):
            return "\(prerequisite.displayName) failed (\(detail))"
        case .notChecked, .none:
            return isProbingCapability(packageID)
                ? "Checking \(prerequisite.displayName)"
                : "\(prerequisite.displayName) not checked"
        }
    }

    private func capabilityPrerequisiteMessage(for packageID: String, readyMessage: String) -> String {
        if isProbingCapability(packageID) {
            return "Checking local prerequisites..."
        }
        guard let (prerequisite, status) = firstUnreadyPrerequisite(for: packageID) else {
            return readyMessage
        }
        switch status {
        case .healthy:
            return readyMessage
        case .unverified(_, let detail):
            return detail
        case .missingBinary:
            return "\(prerequisite.displayName) is not installed. \(prerequisite.installHint)"
        case .unauthenticated(let detail):
            return "\(prerequisite.displayName) needs authentication: \(detail). \(prerequisite.authHint ?? "")"
        case .authorizationRequired(let detail, _):
            return "\(prerequisite.displayName) needs authorization: \(detail). Open Manage Capabilities to approve access."
        case .unresponsive(let detail):
            return "\(prerequisite.displayName) did not respond: \(detail)"
        case .notChecked(let detail): return "\(prerequisite.displayName): \(detail)."
        case .none:
            return "Re-check \(prerequisite.displayName)."
        }
    }

    private func capabilityPrerequisiteSymbol(for packageID: String) -> String {
        if capabilityPrerequisitesReady(for: packageID) {
            return "checkmark.circle.fill"
        }
        return "exclamationmark.triangle.fill"
    }

    private func capabilityPrerequisiteColor(for packageID: String) -> Color {
        capabilityPrerequisitesReady(for: packageID) ? Stanford.paloAltoGreen : Stanford.poppy
    }
}
