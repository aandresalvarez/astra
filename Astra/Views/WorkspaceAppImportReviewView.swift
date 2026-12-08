import SwiftUI
import UniformTypeIdentifiers
import ASTRAModels

/// Slice 7: review-before-install UI for an exported `.astra-app` package. Picks a package,
/// builds a `WorkspaceAppPackageImportReview` (validation + trust + dependency mapping + storage),
/// and installs through the governed `WorkspaceAppPackageService` only when the review clears
/// (no blockers, all required dependencies resolvable). Self-contained: takes the target workspace
/// and reads `modelContext` from the environment, so it needs no ContentView wiring.
struct WorkspaceAppImportReviewView: View {
    let workspace: Workspace
    /// When set (e.g. from the package library), the review loads this package on appear
    /// instead of starting at the picker — so library → review → install is one flow.
    var initialPackageURL: URL? = nil
    var onInstalled: (WorkspaceApp) -> Void
    var onCancel: () -> Void

    @Environment(\.modelContext) private var modelContext
    @State private var review: WorkspaceAppPackageImportReview?
    @State private var pickerPresented = false
    @State private var accessingURL: URL?
    @State private var statusMessage = ""
    @State private var didLoadInitial = false
    /// The package whose review is being built off the main actor. It is the only owner of the
    /// in-flight load: a newer request replaces it, and a result for an older one is dropped.
    @State private var reviewRequest: ReviewRequest?
    @State private var isInstalling = false
    /// The running install, cancelled if the sheet goes away before it inserts anything.
    @State private var installTask: Task<Void, Never>?

    private struct ReviewRequest: Equatable {
        let id = UUID()
        let packageURL: URL
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if let review {
                        reviewBody(review)
                    } else if reviewRequest != nil {
                        loadingState
                    } else {
                        emptyState
                    }
                }
                .frame(maxWidth: 720, alignment: .leading)
                .padding(24)
            }
        }
        .frame(minWidth: 560, minHeight: 460)
        .background(Stanford.panelBackground)
        .accessibilityIdentifier("WorkspaceAppImportReviewView")
        .fileImporter(isPresented: $pickerPresented, allowedContentTypes: [.directory], allowsMultipleSelection: false, onCompletion: handlePick)
        .onAppear {
            guard !didLoadInitial, let initialPackageURL else { return }
            didLoadInitial = true
            loadReview(packageURL: initialPackageURL)
        }
        .interactiveDismissDisabled(isInstalling)
        .onDisappear {
            // The sheet can still go away mid-install (window closed). Cancel so the task stops
            // after validation instead of inserting an app nobody is looking at.
            installTask?.cancel()
            stopAccessing()
        }
        .task(id: reviewRequest) { await buildRequestedReview() }
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: "square.and.arrow.down.on.square")
                .font(Stanford.ui(20, weight: .semibold))
                .foregroundStyle(Stanford.lagunita)
            VStack(alignment: .leading, spacing: 2) {
                Text("Import App").font(Stanford.heading(20)).foregroundStyle(.primary)
                Text(workspace.name).font(Stanford.caption(12)).foregroundStyle(.secondary)
            }
            Spacer()
            if !statusMessage.isEmpty {
                Text(statusMessage).font(Stanford.caption(12)).foregroundStyle(.secondary)
            }
            Button("Cancel") { stopAccessing(); onCancel() }
                .buttonStyle(.borderless)
                .disabled(isInstalling)
            Button(action: install) { Label("Install", systemImage: "square.and.arrow.down") }
                .buttonStyle(.borderedProminent)
                .disabled(review?.canInstall != true || isInstalling)
                .help(review?.canInstall == true ? "Install into \(workspace.name)" : "Resolve blockers and required dependencies first")
        }
        .padding(.horizontal, 24).padding(.vertical, 16)
        .background(Color.primary.opacity(0.025))
        .overlay(alignment: .bottom) { Rectangle().fill(Stanford.separator).frame(height: 1) }
    }

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Choose a .astra-app package to review before installing it into this workspace.")
                .font(Stanford.ui(14)).foregroundStyle(.secondary)
            Button(action: { pickerPresented = true }) { Label("Choose Package…", systemImage: "folder") }
                .buttonStyle(.bordered)
        }
    }

    private var loadingState: some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text("Reviewing package…").font(Stanford.ui(14)).foregroundStyle(.secondary)
        }
        .accessibilityIdentifier("WorkspaceAppImportReviewView-loading")
    }

    @ViewBuilder
    private func reviewBody(_ review: WorkspaceAppPackageImportReview) -> some View {
        section("Package") {
            infoRow("Name", review.packageName)
            infoRow("Version", review.version)
            infoRow("Requires ASTRA", "≥ \(review.minimumASTRAVersion)")
            infoRow("Permission mode", review.permissionMode.rawValue)
            infoRow("Storage tables", review.storageTables.isEmpty ? "None" : review.storageTables.map(\.name).joined(separator: ", "))
        }

        if let trust = review.trustSummary {
            section("Trust") {
                infoRow("Signer", trust.signerIdentity)
                infoRow("Status", trust.statusLabel)
            }
        }

        if review.report.issues.isEmpty {
            WorkspaceAppDetailNotice(title: "Ready to install", message: "The package validated cleanly. It installs as a draft until you enable it.", systemImage: "checkmark.seal")
        } else {
            section("Validation — \(review.report.blockers.count) blockers, \(review.report.warnings.count) warnings") {
                ForEach(Array(review.report.issues.enumerated()), id: \.offset) { _, issue in
                    WorkspaceAppDetailNotice(
                        title: issue.severity.rawValue.capitalized,
                        message: "\(issue.path): \(issue.message)",
                        systemImage: issue.severity == .blocker ? "xmark.octagon" : "exclamationmark.triangle"
                    )
                }
            }
        }

        if !review.dependencyMappings.isEmpty {
            section("Dependencies") {
                ForEach(review.dependencyMappings) { dep in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Image(systemName: dep.isMapped ? "checkmark.circle" : (dep.isRequired ? "exclamationmark.triangle" : "circle"))
                            .font(Stanford.caption(12))
                            .foregroundStyle(dep.isMapped ? Stanford.paloAltoGreen : (dep.isRequired ? Color.red : Color.secondary))
                        VStack(alignment: .leading, spacing: 1) {
                            Text(dep.familyName).font(Stanford.caption(12).weight(.medium)).foregroundStyle(.primary)
                            Text(dep.operationSummary).font(Stanford.caption(11)).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Text(dep.statusLabel).font(Stanford.caption(11)).foregroundStyle(.secondary)
                    }
                }
            }
        }

        Button("Choose a different package…") { stopAccessing(); self.review = nil; pickerPresented = true }
            .buttonStyle(.borderless)
            .disabled(isInstalling)
    }

    // MARK: - Actions

    private func handlePick(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            guard let url = urls.first else { return }
            loadReview(packageURL: url)
        case .failure(let error):
            statusMessage = "Couldn't open package: \(error.localizedDescription)"
        }
    }

    /// Starts a review. Validation reads, hashes and scans every package file, so it runs in
    /// `buildRequestedReview()` off the main actor; this only records the request.
    private func loadReview(packageURL url: URL) {
        stopAccessing()
        accessingURL = url.startAccessingSecurityScopedResource() ? url : nil
        review = nil
        statusMessage = ""
        reviewRequest = ReviewRequest(packageURL: url)
    }

    private func buildRequestedReview() async {
        guard let request = reviewRequest else { return }
        let built = await WorkspaceAppPackageImportReviewer.reviewOffMain(packageURL: request.packageURL)
        guard !Task.isCancelled, reviewRequest == request else { return }
        review = built
        reviewRequest = nil
        statusMessage = built.canInstall ? "Ready to install." : "Resolve the issues below before installing."
    }

    /// Re-validates off the main actor (the files may have changed since the review), then
    /// installs on the main actor with that fresh report, as `importPackage(at:into:…)` did inline.
    private func install() {
        guard let review, review.canInstall, !isInstalling else { return }
        isInstalling = true
        statusMessage = "Installing…"
        let packageURL = review.packageURL
        installTask = Task { @MainActor in
            let report = await WorkspaceAppPackageImportReviewer.validateOffMain(packageURL: packageURL)
            defer {
                isInstalling = false
                installTask = nil
            }
            // Nothing has been inserted yet; a dismissed sheet must not install.
            guard !Task.isCancelled else { return }
            do {
                let result = try WorkspaceAppPackageService().importPackage(
                    at: packageURL,
                    validatedBy: report,
                    into: workspace,
                    modelContext: modelContext,
                    revalidatesLateFileFailure: false
                )
                stopAccessing()
                onInstalled(result.app)
            } catch is WorkspaceAppPackageChangedAfterValidation {
                // A package file changed after validation. Explain it with a fresh off-main report,
                // the same message the service's own re-validation produced.
                let fresh = await WorkspaceAppPackageImportReviewer.validateOffMain(packageURL: packageURL)
                statusMessage = "Install failed: \(WorkspaceAppPackageError.invalidPackage(fresh).localizedDescription)"
            } catch {
                statusMessage = "Install failed: \(error.localizedDescription)"
            }
        }
    }

    private func stopAccessing() {
        accessingURL?.stopAccessingSecurityScopedResource()
        accessingURL = nil
    }

    // MARK: - Helpers

    @ViewBuilder
    private func section(_ title: String, @ViewBuilder _ content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(Stanford.caption(13).weight(.semibold)).foregroundStyle(.primary)
            content()
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.025))
        .clipShape(RoundedRectangle(cornerRadius: WorkspaceAppsPresentation.cardCornerRadius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: WorkspaceAppsPresentation.cardCornerRadius, style: .continuous).stroke(Stanford.borderRest, lineWidth: 1))
    }

    private func infoRow(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(label).font(Stanford.caption(12).weight(.medium)).foregroundStyle(.secondary).frame(width: 130, alignment: .leading)
            Text(value).font(Stanford.caption(12)).foregroundStyle(.primary).fixedSize(horizontal: false, vertical: true)
        }
    }
}
