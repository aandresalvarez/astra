import SwiftUI
import SwiftData
import AppKit
import UniformTypeIdentifiers
import ASTRACore
import ASTRAModels

struct FeedbackReportView: View {
    let launch: FeedbackReportLaunch
    let hostLeaseID: UUID
    let onDismiss: () -> Void
    let onHostDeactivationSettled: (Bool) -> Void

    @Environment(\.modelContext) private var modelContext
    @EnvironmentObject private var crashOfferService: FeedbackCrashOfferService
    @Query private var reports: [FeedbackReport]
    @State private var form: FeedbackReportFormState
    @State private var initialForm: FeedbackReportFormState
    @State private var preview: FeedbackReportPreparedPreview?
    @State private var invalidatingPreview: FeedbackReportPreparedPreview?
    @State private var isPreparing = false
    @State private var formRevision = 0
    @State private var preparationWork: FeedbackReportOwnedWork?
    @State private var invalidationWork: FeedbackReportOwnedWork?
    @State private var progressSaveTask: Task<Void, Never>?
    @State private var errorMessage: String?
    @State private var showDismissChoices = false
    @State private var showPreparedDiscardChoices = false
    @State private var isRestoring = false
    @State private var explicitDismissalCompleted = false
    @State private var isExporting = false
    @State private var manualExportMessage: String?
    @State private var showsEvidenceChoices = false

    init(
        launch: FeedbackReportLaunch,
        hostLeaseID: UUID,
        onDismiss: @escaping () -> Void,
        onHostDeactivationSettled: @escaping (Bool) -> Void
    ) {
        self.launch = launch
        self.hostLeaseID = hostLeaseID
        self.onDismiss = onDismiss
        self.onHostDeactivationSettled = onHostDeactivationSettled
        let initial = FeedbackReportFormState(launch: launch)
        _form = State(initialValue: initial)
        _initialForm = State(initialValue: initial)
        let reportID = launch.id
        _reports = Query(filter: #Predicate<FeedbackReport> { $0.id == reportID })
    }

    private var report: FeedbackReport? { reports.first }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    if let report { statusCard(report) }
                    statementCard.disabled(!interactionPolicy.canEdit || isExporting)
                    evidenceCard.disabled(!interactionPolicy.canEdit || isExporting)
                    if let preview { disclosureCard(preview) }
                    if let errorMessage {
                        Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                            .font(Stanford.caption(12))
                            .foregroundStyle(Stanford.failed)
                            .accessibilityLabel("Report error: \(errorMessage)")
                    }
                    if let manualExportMessage {
                        Label(manualExportMessage, systemImage: "checkmark.circle.fill")
                            .font(Stanford.caption(12))
                            .foregroundStyle(Stanford.paloAltoGreen)
                    }
                }
                .padding(24)
            }
            Divider()
            footer
        }
        .frame(width: 680, height: 720)
        .background(Stanford.panelBackground)
        .accessibilityIdentifier(FeedbackReportAccessibilityID.sheet)
        .interactiveDismissDisabled(
            hasMeaningfulProgress || isPreparing || isExporting || report != nil || preview != nil || invalidatingPreview != nil
        )
        .appAlert(isPresented: $showDismissChoices) {
            AppAlert("Keep this report as a draft?", "Keeping the draft preserves your description. Discarding is permanent.") {
                AppAlertButton("Keep Draft", accessibilityID: FeedbackReportAccessibilityID.keepDraft) {
                    finishDismiss(keepingDraft: true)
                }
                AppAlertButton("Discard Report", role: .destructive, accessibilityID: FeedbackReportAccessibilityID.discard) {
                    finishDismiss(keepingDraft: false)
                }
                AppAlertButton("Continue Editing", role: .cancel)
            }
        }
        .appAlert(isPresented: $showPreparedDiscardChoices) {
            AppAlert(
                "Discard this prepared report?",
                "Discarding permanently removes the prepared report and its local evidence. Closing keeps it available for later."
            ) {
                AppAlertButton("Close Without Discarding") { onDismiss() }
                AppAlertButton("Discard Report", role: .destructive) { finishDismiss(keepingDraft: false) }
                AppAlertButton("Continue Reviewing", role: .cancel)
            }
        }
        .onChange(of: form) { _, _ in
            guard !isRestoring else { return }
            formRevision += 1
            manualExportMessage = nil
            if let preview {
                self.preview = nil
                invalidatingPreview = preview
                let invalidationRevision = formRevision
                invalidationWork = FeedbackReportOwnedWork.start {
                    try service.invalidatePreparedPreview(preview)
                    if invalidatingPreview == preview {
                        invalidatingPreview = nil
                        if invalidationRevision <= formRevision {
                            scheduleProgressSave()
                        }
                    }
                } onFailure: { error in
                    errorMessage = safeMessage(error)
                    return .generic
                }
            }
            scheduleProgressSave()
        }
        .task {
            guard report != nil else { return }
            do {
                isRestoring = true
                defer { isRestoring = false }
                let status = try report?.requireLocalStatus()
                let restored = if status == .queued {
                    try service.restoredManualExportForm(reportID: launch.id, launch: launch)
                } else {
                    try service.restoredForm(reportID: launch.id, launch: launch)
                }
                form = restored
                initialForm = restored
                if status == .prepared || status == .queued {
                    preview = try service.restoredManualExportPreview(
                        reportID: launch.id,
                        launch: launch,
                        form: restored
                    )
                }
            } catch { errorMessage = safeMessage(error) }
        }
        .onDisappear {
            progressSaveTask?.cancel()
            clearCompletedOwnedWorkBeforeDismissal()
            let ownedWork = [preparationWork, invalidationWork].compactMap { $0 }
            Task { @MainActor in
                var resolvedCleanupKeys: Set<FeedbackPreparedPreviewCleanupKey> = []
                let settled = await FeedbackReportTaskSettlement.cancelAndFinalize(
                    ownedWork,
                    isResolvedRetainedCleanup: { resolvedCleanupKeys.contains($0) }
                ) {
                    // Read staged ownership only after work reaches a terminal
                    // receipt. A late invalidation failure therefore remains
                    // visible to the trusted cleanup boundary.
                    let stagedPreview = preview ?? invalidatingPreview
                    if let stagedPreview,
                       let cleanupKey = try invalidateForLiveClose(stagedPreview) {
                        resolvedCleanupKeys.insert(cleanupKey)
                    }
                    try service.settleForHostDeactivation(
                        launch: launch,
                        form: form,
                        preview: nil,
                        shouldPersist: FeedbackReportHostDeactivationPersistencePolicy.shouldPersist(
                            explicitDismissalCompleted: explicitDismissalCompleted,
                            hasStoredReport: report != nil,
                            hasMeaningfulProgress: hasMeaningfulProgress
                        )
                    )
                    preview = nil
                    invalidatingPreview = nil
                }
                guard settled else {
                    AppLogger.error(
                        "Feedback host deactivation could not settle owned work",
                        category: "Diagnostics"
                    )
                    switch FeedbackReportTaskSettlement.recoverAfterLateSuccess(
                        ownedWork,
                        onSuccess: {
                            onHostDeactivationSettled(true)
                            onDismiss()
                        }
                    ) {
                    case .alreadySucceeded:
                        onHostDeactivationSettled(true)
                        onDismiss()
                    case .observing:
                        onHostDeactivationSettled(false)
                    case .unrecoverable:
                        onHostDeactivationSettled(false)
                    }
                    return
                }
                onHostDeactivationSettled(true)
                onDismiss()
            }
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            Image(systemName: "exclamationmark.bubble")
                .font(Stanford.ui(18, weight: .semibold))
                .foregroundStyle(Stanford.interactive)
                .frame(width: 36, height: 36)
                .background(Stanford.interactive.opacity(0.1))
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
                Text("Report a Problem").font(Stanford.pageTitle(22))
                Text("Review exactly what will be queued or exported from this Mac.")
                    .font(Stanford.caption(12)).foregroundStyle(Stanford.textSecondary)
            }
            Spacer()
            Button("Close") { requestDismiss() }
                .formButton()
                .keyboardShortcut(.cancelAction)
                .disabled(isExporting)
                .accessibilityIdentifier(FeedbackReportAccessibilityID.close)
        }
        .padding(18)
    }

    private func statusCard(_ report: FeedbackReport) -> some View {
        Group {
            if let status = try? report.requireLocalStatus() {
                let presentation = FeedbackReportStatusPresentation.make(status: status)
                Label {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(presentation.title).font(Stanford.body(14).weight(.semibold))
                        Text(presentation.detail).font(Stanford.caption(12)).foregroundStyle(Stanford.textSecondary)
                    }
                } icon: {
                    Image(systemName: presentation.symbol)
                }
            } else {
                Label("Stored report status is invalid. No action was taken.", systemImage: "exclamationmark.octagon")
                    .foregroundStyle(Stanford.failed)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Stanford.interactive.opacity(0.06))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .accessibilityIdentifier(FeedbackReportAccessibilityID.status)
    }

    private var statementCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("What happened").font(Stanford.pageTitle(16))
            field("What were you trying to do?", text: $form.intendedOutcome, id: FeedbackReportAccessibilityID.intendedOutcome)
            field("What actually happened?", text: $form.actualResult, id: FeedbackReportAccessibilityID.actualResult)
            field("What did you expect?", text: $form.expectedResult, id: FeedbackReportAccessibilityID.expectedResult)
            Toggle("This blocked my work", isOn: $form.workBlocked)
                .formCheckbox()
                .font(Stanford.ui(13))
                .accessibilityIdentifier(FeedbackReportAccessibilityID.workBlocked)
        }
    }

    private func field(_ title: String, text: Binding<String>, id: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(Stanford.caption(12).weight(.semibold))
            TextEditor(text: text)
                .frame(minHeight: 58)
                .formEditor()
                .accessibilityIdentifier(id)
        }
    }

    private var evidenceCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Evidence from \(evidenceWindowLabel)").font(Stanford.pageTitle(16))
            Text("ASTRA includes every available evidence type, sanitizes it, and safely skips anything missing. You can review the exact files before sharing.")
                .font(Stanford.caption(12)).foregroundStyle(Stanford.textSecondary)
            DisclosureGroup("Change included evidence", isExpanded: $showsEvidenceChoices) {
                VStack(alignment: .leading, spacing: 10) {
                    Toggle("Application logs", isOn: $form.selections.includeApplicationLogs)
                        .accessibilityIdentifier(FeedbackReportAccessibilityID.applicationLogs)
                    if launch.taskID != nil {
                        Toggle("Task logs", isOn: $form.selections.includeTaskLogs)
                            .accessibilityIdentifier(FeedbackReportAccessibilityID.taskLogs)
                    }
                    Toggle("Browser interaction details", isOn: $form.selections.includeBrowserEvidence)
                        .accessibilityIdentifier(FeedbackReportAccessibilityID.browserEvidence)
                    Toggle("Browser screenshots", isOn: $form.selections.includeScreenshots)
                        .accessibilityIdentifier(FeedbackReportAccessibilityID.screenshots)
                    Toggle("macOS crash diagnostics", isOn: $form.selections.includeMacOSDiagnostics)
                        .accessibilityIdentifier(FeedbackReportAccessibilityID.macOSDiagnostics)
                    Text("Browser screenshots can contain visible page content. Uncheck any evidence you do not want to share.")
                        .font(Stanford.caption(11))
                        .foregroundStyle(Stanford.textSecondary)
                }
                .formCheckbox()
                .padding(.leading, FormDisclosureStyle.labelInset)
            }
            .formDisclosure()
            .font(Stanford.ui(13))
        }
    }

    private func disclosureCard(_ preview: FeedbackReportPreparedPreview) -> some View {
        let presentation = FeedbackEvidencePreviewPresentation(preview: preview)
        return VStack(alignment: .leading, spacing: 12) {
            Text("Exact disclosure preview").font(Stanford.pageTitle(16))
            Text("Manifest \(presentation.manifestSHA256) · \(presentation.totalByteCount) bytes")
                .font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
            ForEach(presentation.rows) { row in
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: row.included ? "checkmark.circle.fill" : "minus.circle")
                        .foregroundStyle(row.included ? Stanford.paloAltoGreen : Stanford.coolGrey)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(row.title).font(Stanford.body(13).weight(.semibold))
                        Text(row.detail).font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
                    }
                }
            }
            ForEach(presentation.warnings) {
                Label($0.message, systemImage: "exclamationmark.triangle").font(Stanford.caption(12))
            }
        }
        .padding(14)
        .background(Stanford.paloAltoGreen.opacity(0.055))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .accessibilityIdentifier(FeedbackReportAccessibilityID.disclosurePreview)
    }

    private var footer: some View {
        HStack {
            Text(preview == nil
                ? "Review the sanitized evidence before sharing."
                : "Export saves a ZIP you can email; it does not upload anything.")
                .font(Stanford.caption(11)).foregroundStyle(Stanford.textSecondary)
            Spacer()
            if preview == nil {
                Button(isPreparing ? "Preparing…" : "Review Evidence") { prepare() }
                    .formButton()
                    .disabled(isPreparing || invalidatingPreview != nil || !form.hasRequiredStatement || !interactionPolicy.canPrepare)
                    .accessibilityIdentifier(FeedbackReportAccessibilityID.reviewEvidence)
            } else {
                Button {
                    exportForManualDelivery()
                } label: {
                    Label(
                        isExporting ? "Exporting…" : "Export for Email…",
                        systemImage: "square.and.arrow.up"
                    )
                }
                .formButton()
                .disabled(isPreparing || isExporting || invalidatingPreview != nil)
                .accessibilityIdentifier(FeedbackReportAccessibilityID.manualExport)

                if interactionPolicy.canQueue {
                    Button("Queue Report") { queue() }
                        .formButton(.primary)
                        .disabled(isPreparing || isExporting || invalidatingPreview != nil)
                        .accessibilityIdentifier(FeedbackReportAccessibilityID.queue)
                }
            }
        }
        .padding(18)
    }

    private var interactionPolicy: FeedbackReportInteractionPolicy {
        FeedbackReportInteractionPolicy.make(
            hasStoredReport: report != nil,
            storedStatus: report.flatMap { try? $0.requireLocalStatus() },
            hasExactPreview: preview != nil,
            hasMeaningfulProgress: hasMeaningfulProgress
        )
    }

    private var hasMeaningfulProgress: Bool {
        !form.intendedOutcome.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !form.actualResult.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !form.expectedResult.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || form.workBlocked
            || form.selections != initialForm.selections
    }

    private var evidenceWindowLabel: String {
        FeedbackEvidenceWindowPresentation.label(
            start: form.evidenceWindowStart,
            end: form.evidenceWindowEnd
        )
    }

    private var service: FeedbackReportPreparationService {
        FeedbackReportPreparationService(
            modelContainer: modelContext.container,
            crashOfferService: crashOfferService
        )
    }

    private func prepare() {
        progressSaveTask?.cancel()
        progressSaveTask = nil
        preparationWork?.cancel()
        isPreparing = true
        errorMessage = nil
        let revision = formRevision
        let preparedForm = form
        preparationWork = FeedbackReportOwnedWork.start {
            defer { isPreparing = false }
            let result = try await service.preparePreview(launch: launch, form: preparedForm)
            if Task.isCancelled || revision != formRevision || preparedForm != form {
                invalidatingPreview = result
                try service.invalidatePreparedPreview(result)
                if invalidatingPreview == result {
                    invalidatingPreview = nil
                }
            } else {
                preview = result
            }
        } onFailure: { error in
            isPreparing = false
            if case FeedbackReportPreparationError.cancelledPreviewCleanupFailed(
                let retainedPreview, _
            ) = error {
                invalidatingPreview = retainedPreview
                let key = FeedbackPreparedPreviewCleanupKey(
                    reportID: retainedPreview.reportID,
                    contextIdentity: retainedPreview.contextIdentity,
                    sourceHostID: launch.hostID,
                    sourceLeaseID: hostLeaseID,
                    directoryURL: retainedPreview.package.directoryURL
                )
                do {
                    try FeedbackPreparedPreviewCleanupOwner.shared.retain(key: key) {
                        try service.invalidatePreparedPreview(retainedPreview)
                    }
                    errorMessage = safeMessage(error)
                    return .retainedCleanup(key)
                } catch {
                    AppLogger.error(
                        "Feedback cleanup capability could not transfer to its lifecycle owner",
                        category: "Diagnostics"
                    )
                }
            }
            errorMessage = safeMessage(error)
            return .generic
        }
    }

    private func queue() {
        guard let preview else { return }
        progressSaveTask?.cancel()
        progressSaveTask = nil
        do {
            self.preview = try service.confirmQueueAndRestoreManualExport(
                preview,
                launch: launch,
                form: form
            )
        } catch {
            errorMessage = safeMessage(error)
        }
    }

    private func exportForManualDelivery() {
        guard let preview else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.zip]
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        panel.nameFieldStringValue = FeedbackManualExportService.suggestedFileName(
            reportID: preview.reportID
        )
        panel.title = "Export Sanitized Feedback"
        panel.message = "Save the exact reviewed package as one ZIP file to attach to an email."
        guard panel.runModal() == .OK, let destinationURL = panel.url else { return }

        isExporting = true
        errorMessage = nil
        manualExportMessage = nil
        defer { isExporting = false }
        do {
            let receipt = try service.exportForManualDelivery(
                preview,
                launch: launch,
                form: form,
                destinationURL: destinationURL
            )
            let size = ByteCountFormatter.string(
                fromByteCount: receipt.byteCount,
                countStyle: .file
            )
            manualExportMessage = "Saved \(receipt.url.lastPathComponent) (\(size)). Nothing was uploaded; attach this ZIP to your email."
            AppLogger.info(
                "Exported reviewed feedback package for manual delivery files=\(receipt.fileCount) bytes=\(receipt.byteCount)",
                category: "Diagnostics"
            )
            NSWorkspace.shared.activateFileViewerSelecting([receipt.url])
        } catch {
            AppLogger.error("Manual feedback export failed", category: "Diagnostics")
            errorMessage = safeMessage(error)
        }
    }

    private func requestDismiss() {
        FeedbackReportClosePolicy.perform(
            hasStoredReport: report != nil,
            storedStatus: report.flatMap { try? $0.requireLocalStatus() },
            hasMeaningfulProgress: hasMeaningfulProgress,
            isPreparing: isPreparing,
            hasPreview: preview != nil,
            isInvalidatingPreview: invalidatingPreview != nil,
            offerDraftChoices: { showDismissChoices = true },
            offerPreparedDiscard: { showPreparedDiscardChoices = true },
            closePresentation: onDismiss
        )
    }

    private func finishDismiss(keepingDraft: Bool) {
        progressSaveTask?.cancel()
        clearCompletedOwnedWorkBeforeDismissal()
        let ownedWork = [preparationWork, invalidationWork].compactMap { $0 }
        Task { @MainActor in
            var resolvedCleanupKeys: Set<FeedbackPreparedPreviewCleanupKey> = []
            let settled = await FeedbackReportTaskSettlement.cancelAndFinalize(
                ownedWork,
                isResolvedRetainedCleanup: { resolvedCleanupKeys.contains($0) }
            ) {
                if let preview {
                    if let cleanupKey = try invalidateForLiveClose(preview) {
                        resolvedCleanupKeys.insert(cleanupKey)
                    }
                    self.preview = nil
                }
                if let invalidatingPreview {
                    if let cleanupKey = try invalidateForLiveClose(invalidatingPreview) {
                        resolvedCleanupKeys.insert(cleanupKey)
                    }
                    self.invalidatingPreview = nil
                }
            }
            clearTerminalOwnedWork()
            guard settled else {
                errorMessage = "Private evidence cleanup is still in progress. Try closing again."
                return
            }
            do {
                switch FeedbackReportDismissPersistencePolicy.action(
                    keepingDraft: keepingDraft,
                    hasStoredReport: report != nil,
                    hasMeaningfulProgress: hasMeaningfulProgress
                ) {
                case .saveDraft:
                    try service.saveProgress(launch: launch, form: form)
                case .discardStoredReport:
                    try service.discard(reportID: launch.id)
                case .closeWithoutPersistence:
                    break
                }
                // The explicit action above is the sole persistence owner for
                // this dismissal. onDisappear still settles cleanup/host
                // ownership, but must not recreate a report that was discarded.
                explicitDismissalCompleted = true
                onDismiss()
            } catch { errorMessage = safeMessage(error) }
        }
    }

    private func clearTerminalOwnedWork() {
        if preparationWork?.isTerminal == true { preparationWork = nil }
        if invalidationWork?.isTerminal == true { invalidationWork = nil }
    }

    private func clearCompletedOwnedWorkBeforeDismissal() {
        if preparationWork?.requiresDismissalSettlement == false { preparationWork = nil }
        if invalidationWork?.requiresDismissalSettlement == false { invalidationWork = nil }
    }

    private func invalidateForLiveClose(
        _ stagedPreview: FeedbackReportPreparedPreview
    ) throws -> FeedbackPreparedPreviewCleanupKey? {
        try FeedbackReportLiveCleanupFinalizer.invalidateIfOwned(
            stagedPreview,
            sourceHostID: launch.hostID,
            sourceLeaseID: hostLeaseID,
            cleanupOwner: .shared
        ) {
            try service.invalidatePreparedPreview(stagedPreview)
        }
    }

    private func scheduleProgressSave() {
        progressSaveTask?.cancel()
        guard interactionPolicy.shouldAutosave,
              preview == nil,
              invalidatingPreview == nil
        else { return }
        let snapshot = form
        progressSaveTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(450))
            guard !Task.isCancelled, snapshot == form else { return }
            do { try service.saveProgress(launch: launch, form: snapshot) }
            catch { errorMessage = safeMessage(error) }
        }
    }

    private func safeMessage(_ error: Error) -> String {
        FeedbackEvidenceSanitizer.sanitize(error.localizedDescription, maximumBytes: 240).text
    }
}

struct FeedbackReportSheetHost: ViewModifier {
    @EnvironmentObject private var router: FeedbackReportRouter
    let hostID: UUID
    @State private var leaseID = UUID()

    func body(content: Content) -> some View {
        content.sheet(item: Binding(
            get: { router.launch(for: hostID, leaseID: leaseID) },
            set: { _ in }
        )) { launch in
            FeedbackReportView(
                launch: launch,
                hostLeaseID: leaseID,
                onDismiss: {
                    router.dismiss(hostID: hostID, reportID: launch.id, leaseID: leaseID)
                },
                onHostDeactivationSettled: { succeeded in
                    router.completeHostDeactivation(
                        hostID: hostID,
                        reportID: launch.id,
                        leaseID: leaseID,
                        succeeded: succeeded
                    )
                }
            )
            .onAppear {
                router.markPresentationMounted(
                    hostID: hostID,
                    reportID: launch.id,
                    leaseID: leaseID
                )
            }
        }
        .onAppear {
            do {
                _ = try FeedbackPreparedPreviewCleanupOwner.shared.retryPendingCleanup(
                    willClean: { key in
                        try router.validateFailedHostSettlement(forCleanup: key)
                    },
                    didClean: { key in
                        try router.resolveFailedHostSettlement(afterCleanup: key)
                    }
                )
            } catch {
                AppLogger.error(
                    "Feedback cleanup remains pending for a prior report",
                    category: "Diagnostics"
                )
            }
            router.register(hostID: hostID, leaseID: leaseID)
        }
        .onDisappear { router.unregister(hostID: hostID, leaseID: leaseID) }
    }
}

extension View {
    func feedbackReportSheetHost(_ hostID: UUID) -> some View {
        modifier(FeedbackReportSheetHost(hostID: hostID))
    }
}
