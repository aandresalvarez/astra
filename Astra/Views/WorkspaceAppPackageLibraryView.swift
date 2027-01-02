import SwiftUI
import UniformTypeIdentifiers
import ASTRAModels

/// Team library: browse a shared folder of `.astra-app` packages, see each one's install
/// state at a glance, and route a chosen package into the import review (full
/// dependency/permission governance) before it installs. The discovery service already
/// existed and is tested; this is its UI.
///
/// Package SIGNING is intentionally deferred (spec §18.15/§25.7: only if remote/team
/// distribution is in scope) — discovery + a governed install is the local team-library
/// workflow. ASTRA is not App-Sandboxed, so a remembered folder path re-reads across
/// launches without a security-scoped bookmark.
struct WorkspaceAppPackageLibraryView: View {
    let workspace: Workspace
    var onInstalled: (WorkspaceApp) -> Void
    var onCancel: () -> Void

    @AppStorage("astra.workspaceApp.libraryPath") private var libraryPath = ""
    @State private var entries: [WorkspaceAppPackageLibraryEntry] = []
    @State private var pickerPresented = false
    @State private var selection: LibrarySelection?
    @State private var statusMessage = ""
    /// Bumped to re-read the folder without a path change (after an install, or re-picking the
    /// same folder). With `libraryPath` it keys the one discovery task that owns `entries`.
    @State private var refreshGeneration = 0
    @State private var isLoading = false
    /// The folder `entries` came from. A load for another folder clears them first, so packages of
    /// the old folder are never shown (or installable) under the new one.
    @State private var loadedPath: String?

    private struct LibrarySelection: Identifiable {
        let url: URL
        var id: String { url.path }
    }

    private struct LibraryLoadKey: Equatable {
        let path: String
        let generation: Int
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    folderRow
                    if entries.isEmpty {
                        if isLoading {
                            loadingState
                        } else {
                            emptyState
                        }
                    } else {
                        ForEach(entries, id: \.packageURL) { entry in
                            entryCard(entry)
                        }
                    }
                }
                .frame(maxWidth: 720, alignment: .leading)
                .padding(24)
            }
        }
        .frame(minWidth: 560, minHeight: 460)
        .background(Stanford.panelBackground)
        .accessibilityIdentifier("WorkspaceAppPackageLibraryView")
        .fileImporter(isPresented: $pickerPresented, allowedContentTypes: [.folder], allowsMultipleSelection: false, onCompletion: handlePickFolder)
        .sheet(item: $selection) { selection in
            WorkspaceAppImportReviewView(
                workspace: workspace,
                initialPackageURL: selection.url,
                onInstalled: { app in self.selection = nil; refresh(); onInstalled(app) },
                onCancel: { self.selection = nil }
            )
        }
        .task(id: LibraryLoadKey(path: libraryPath, generation: refreshGeneration)) {
            await loadEntries(path: libraryPath)
        }
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: "books.vertical")
                .font(Stanford.ui(20, weight: .semibold))
                .foregroundStyle(Stanford.interactive)
            VStack(alignment: .leading, spacing: 2) {
                Text("App Library").font(Stanford.pageTitle(20)).foregroundStyle(.primary)
                Text(workspace.name).font(Stanford.caption(12)).foregroundStyle(Stanford.textSecondary)
            }
            Spacer()
            if !statusMessage.isEmpty {
                Text(statusMessage).font(Stanford.caption(12)).foregroundStyle(Stanford.textSecondary)
            }
            Button("Done", action: onCancel).formButton(.primary)
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 16)
        .overlay(alignment: .bottom) { Rectangle().fill(Stanford.separator).frame(height: 1) }
    }

    private var folderRow: some View {
        HStack(spacing: 8) {
            Image(systemName: "folder").foregroundStyle(Stanford.textSecondary)
            Text(libraryPath.isEmpty ? "No shared folder chosen" : libraryPath)
                .font(Stanford.caption(12))
                .foregroundStyle(libraryPath.isEmpty ? Stanford.textSecondary : .primary)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer()
            Button("Choose folder…") { pickerPresented = true }
                .formButton()
                .controlSize(.small)
        }
    }

    private var loadingState: some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text("Reading packages…").font(Stanford.caption(12)).foregroundStyle(Stanford.textSecondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 8)
        .accessibilityIdentifier("WorkspaceAppPackageLibraryView-loading")
    }

    @ViewBuilder
    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(libraryPath.isEmpty ? "Pick a shared folder of ASTRA app packages." : "No ASTRA app packages found in this folder.")
                .font(Stanford.caption(12).weight(.medium))
                .foregroundStyle(.primary)
            Text("Apps are shared as .astra-app packages. Choose a folder your team syncs to discover them here.")
                .font(Stanford.caption(11))
                .foregroundStyle(Stanford.textSecondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 8)
    }

    private func entryCard(_ entry: WorkspaceAppPackageLibraryEntry) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(entry.appName ?? entry.packageURL.lastPathComponent)
                    .font(Stanford.ui(13, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                if let version = entry.version {
                    Text("v\(version)").font(Stanford.caption(11)).foregroundStyle(Stanford.textSecondary)
                }
                Spacer()
                Text(installStateLabel(entry.installState))
                    .font(Stanford.caption(10).weight(.semibold))
                    .foregroundStyle(Stanford.textSecondary)
            }
            if let first = entry.blockerMessages.first {
                Text(first).font(Stanford.caption(11)).foregroundStyle(Stanford.statusWarn).lineLimit(2)
            }
            HStack {
                Spacer()
                Button("Review & install") { selection = LibrarySelection(url: entry.packageURL) }
                    .formButton()
                    .controlSize(.small)
            }
        }
        .padding(12)
        .background(Stanford.cardBackground)
        .clipShape(RoundedRectangle(cornerRadius: WorkspaceAppsPresentation.cardCornerRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: WorkspaceAppsPresentation.cardCornerRadius, style: .continuous)
                .stroke(Stanford.borderRest, lineWidth: 1)
        )
    }

    private func installStateLabel(_ state: WorkspaceAppPackageInstallState) -> String {
        switch state {
        case .decoded, .validated: return "Available"
        case .needsDependencyMapping: return "Needs setup"
        case .needsPermissionReview: return "Needs review"
        case .readyToInstall: return "Ready"
        case .installedDisabled: return "Installed (disabled)"
        case .installedReady: return "Installed"
        case .blocked: return "Blocked"
        }
    }

    // MARK: - Actions

    private func handlePickFolder(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            guard let url = urls.first else { return }
            libraryPath = url.path
            refresh()
        case .failure(let error):
            statusMessage = "Couldn't open folder: \(error.localizedDescription)"
        }
    }

    /// Asks the discovery task to re-read the folder.
    private func refresh() {
        refreshGeneration += 1
    }

    /// Discovery validates every package (file reads, checksums, JSONL scans), so it runs off the
    /// main actor; a newer key cancels this task and its result is dropped.
    private func loadEntries(path: String) async {
        guard !path.isEmpty else {
            entries = []
            loadedPath = nil
            isLoading = false
            return
        }
        if loadedPath != path {
            entries = []
            loadedPath = nil
            statusMessage = ""
        }
        isLoading = true
        let url = URL(fileURLWithPath: path, isDirectory: true)
        let discovered = await WorkspaceAppPackageLibraryService.discoverPackagesOffMain(in: url)
        guard !Task.isCancelled else { return }
        entries = discovered
        loadedPath = path
        isLoading = false
        statusMessage = entries.isEmpty ? "" : "\(entries.count) package\(entries.count == 1 ? "" : "s")"
    }
}
