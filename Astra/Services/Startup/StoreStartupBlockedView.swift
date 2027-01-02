import AppKit
import SwiftData
import SwiftUI
import UniformTypeIdentifiers
import ASTRAModels
import ASTRAPersistence

struct StoreStartupBlockedView: View {
    let blocker: PersistentStoreRecoveryBlocker
    @ObservedObject var appUpdateController: AppUpdateController
    @State private var confirmsFreshStore = false
    @State private var copiedDetails = false
    @State private var actionError: String?
    @State private var pluginChangesPending = PluginOperationJournals.hasPending()
    @State private var contentHeight: CGFloat = 0

    var body: some View {
        let actions = PersistentStoreRecoveryPolicy.availableActions(
            blocker.actions, pluginChangesPending: pluginChangesPending)
        let layout = PersistentStoreRecoveryActionLayout(actions: actions)
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Label(blocker.title, systemImage: "externaldrive.badge.exclamationmark")
                    .font(Stanford.pageTitle(24))
                    .foregroundStyle(Stanford.black)

                Text(blocker.message)
                    .font(Stanford.body(15))
                    .foregroundStyle(Stanford.coolGrey)
                    .fixedSize(horizontal: false, vertical: true)

                Text("ASTRA left the persistent store unchanged. Recovery actions operate on the reader or a verified copy, never by downgrading this store.")
                    .font(Stanford.caption(12))
                    .foregroundStyle(Stanford.coolGrey)

                VStack(alignment: .leading, spacing: 6) {
                    Text(diagnosticReport)
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                        .foregroundStyle(Stanford.coolGrey)
                        .fixedSize(horizontal: false, vertical: true)
                    Button(copiedDetails ? "Copied" : "Copy Details") {
                        copyDetails()
                    }
                    .buttonStyle(.link)
                    .font(Stanford.caption(12))
                }

                if blocker.actions.contains(.checkForUpdates),
                   let status = appUpdateController.statusMessage {
                    Text(status)
                        .font(Stanford.caption(12))
                        .foregroundStyle(Stanford.coolGrey)
                }

                if actions.count < blocker.actions.count {
                    Text(PersistentStoreRecoveryPolicy.pendingPluginChangesNote)
                        .font(Stanford.caption(12))
                        .foregroundStyle(Stanford.coolGrey)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if let actionError {
                    Text(actionError)
                        .font(Stanford.caption(12))
                        .foregroundStyle(.red)
                }

                // Side by side when they fit, stacked at the trailing edge
                // in a narrow window, so no title is ever cut off.
                ViewThatFits(in: .horizontal) {
                    HStack {
                        Spacer(minLength: 0)
                        actionButtons(layout)
                    }
                    VStack(alignment: .trailing) {
                        actionButtons(layout)
                    }
                    .frame(maxWidth: .infinity, alignment: .trailing)
                }
            }
            .padding(32)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
            .frame(maxWidth: StoreStartupBlockedWindowLayout.maximumContentWidth, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .frame(
            minWidth: StoreStartupBlockedWindowLayout.minimumContentSize.width,
            minHeight: StoreStartupBlockedWindowLayout.minimumContentSize.height
        )
        .background(Stanford.panelBackground)
        .background {
            StoreStartupBlockedWindowConfigurator(contentHeight: contentHeight)
                .frame(width: 0, height: 0)
        }
        .task {
            await runAutomaticRecovery()
        }
        .alert("Start with a new store?", isPresented: $confirmsFreshStore) {
            Button("Start with New Store") {
                startFreshStore()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(PersistentStoreRecoveryPolicy.freshStoreConfirmation)
        }
    }

    @ViewBuilder
    private func actionButtons(_ layout: PersistentStoreRecoveryActionLayout) -> some View {
        if !layout.menu.isEmpty {
            Menu("Recovery Options") {
                ForEach(Array(layout.menu.enumerated()), id: \.offset) { _, action in
                    Button(actionTitle(action)) {
                        perform(action)
                    }
                }
            }
            .fixedSize()
        }
        if let action = layout.secondary {
            Button(actionTitle(action)) {
                perform(action)
            }
            .fixedSize()
        }
        if let action = layout.primary {
            Button(actionTitle(action)) {
                perform(action)
            }
            .buttonStyle(StanfordButtonStyle())
            .fixedSize()
        }
    }

    /// What ASTRA does without a click while this screen is up: it looks
    /// for an update, or it continues by itself once the other copy of ASTRA
    /// lets go of the store.
    private func runAutomaticRecovery() async {
        switch blocker.automaticRecovery {
        case .checkForUpdates?:
            // Give the updater a moment to finish starting.
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            appUpdateController.checkForUpdatesFromButton()
        case .waitForStoreLease?:
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled else { return }
                if Self.storeLeaseIsFree() {
                    relaunch(bundleURL: Bundle.main.bundleURL, auditResult: "store_lease_released_relaunch_scheduled")
                    return
                }
            }
        case nil:
            return
        }
    }

    /// Takes the lease and lets go of it at once: free means the next launch
    /// can own the store.
    private static func storeLeaseIsFree() -> Bool {
        let info = AppBuildInfo.current
        guard let lease = try? PersistentStoreLease.acquire(
            at: WorkspaceRecoveryService.storeLeaseURL,
            owner: .init(channel: info.channelRawValue, version: info.version, build: info.build)
        ) else { return false }
        lease.release()
        return true
    }

    private var diagnosticReport: String {
        let info = AppBuildInfo.current
        let os = ProcessInfo.processInfo.operatingSystemVersion
        return PersistentStoreRecoveryPolicy.diagnosticReport(
            blocker: blocker,
            version: info.version,
            build: info.build,
            channel: info.channelRawValue,
            schemaVersion: info.schemaVersion,
            osVersion: "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)"
        )
    }

    private func copyDetails() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(blocker.title + "\n" + diagnosticReport, forType: .string)
        copiedDetails = true
    }

    private func actionTitle(_ action: PersistentStoreRecoveryAction) -> String {
        switch action {
        case .startFreshStore: "Start with a New Store…"
        case .openCompatibleBuild: "Restart with Compatible Build"
        case .locateCompatibleBuild: "Locate Compatible Build…"
        case .checkForUpdates: "Update ASTRA"
        case .retry: "Try Again"
        case .chooseStore: "Choose Another Store…"
        case .revealStore: "Show Store"
        case .quit: "Quit ASTRA"
        }
    }

    private func perform(_ action: PersistentStoreRecoveryAction) {
        actionError = nil
        switch action {
        case .startFreshStore:
            confirmsFreshStore = true
        case .openCompatibleBuild(let bundlePath):
            relaunch(bundleURL: URL(fileURLWithPath: bundlePath), auditResult: "compatible_build_relaunch_scheduled")
        case .locateCompatibleBuild(let requiredSchemaVersion):
            locateCompatibleBuild(requiredSchemaVersion: requiredSchemaVersion)
        case .checkForUpdates:
            appUpdateController.checkForUpdatesFromButton()
        case .retry:
            relaunch(bundleURL: Bundle.main.bundleURL, auditResult: "retry_relaunch_scheduled")
        case .chooseStore:
            chooseStore()
        case .revealStore:
            NSWorkspace.shared.activateFileViewerSelecting([WorkspaceRecoveryService.storeURL])
        case .quit:
            NSApplication.shared.terminate(nil)
        }
    }

    private func startFreshStore() {
        do {
            _ = try FreshStoreRecoveryService.createAndActivateFreshStore()
            relaunch(bundleURL: Bundle.main.bundleURL, auditResult: "fresh_store_relaunch_scheduled")
        } catch {
            actionError = "ASTRA could not start a new store: \(error.localizedDescription)"
        }
    }

    private func locateCompatibleBuild(requiredSchemaVersion: Int) {
        let panel = NSOpenPanel()
        Self.configureCompatibleBuildPanel(panel, requiredSchemaVersion: requiredSchemaVersion)
        guard panel.runModal() == .OK, let bundleURL = panel.url else { return }
        guard let candidate = CompatibleASTRABuildRegistry.compatibleBuild(
            at: bundleURL,
            requiredSchemaVersion: requiredSchemaVersion,
            channel: AppBuildInfo.current.channelRawValue
        ) else {
            actionError = "That app is not a compatible ASTRA Dev build for schema V\(requiredSchemaVersion)."
            return
        }
        relaunch(
            bundleURL: URL(fileURLWithPath: candidate.bundlePath),
            auditResult: "located_compatible_build_relaunch_scheduled"
        )
    }

    static func configureCompatibleBuildPanel(
        _ panel: NSOpenPanel,
        requiredSchemaVersion: Int
    ) {
        // Application bundles are packages presented as selectable files by
        // NSOpenPanel. Treating them as directories leaves the requested
        // ASTRA.app bundle disabled in the picker.
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.applicationBundle]
        panel.message = "Choose an ASTRA Dev build that supports schema V\(requiredSchemaVersion) or newer."
    }

    private func chooseStore() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.message = "Choose an ASTRA store. ASTRA will validate and copy it before activation."
        guard panel.runModal() == .OK, let sourceURL = panel.url else { return }
        if let channelFailure = PersistentStoreRecoveryPolicy.storeSelectionChannelFailureMessage(
            metadata: PersistentStoreCompatibilityService.readMetadata(for: sourceURL),
            currentChannel: AppBuildInfo.current.channelRawValue
        ) {
            actionError = channelFailure
            return
        }
        do {
            let recoveryURL = try WorkspaceRecoveryService.makeRecoveryStoreURL()
            try WorkspaceRecoveryService.copyStoreSnapshot(from: sourceURL, to: recoveryURL)
            let assessment = PersistentStoreCompatibilityService.assess(
                storeURL: recoveryURL,
                latestSupportedSchemaVersion: ASTRASchema.currentVersion
            )
            if let validationFailure = PersistentStoreRecoveryPolicy.storeSelectionFailureMessage(
                assessment: assessment,
                supportedSchemaVersion: ASTRASchema.currentVersion
            ) {
                actionError = validationFailure
                return
            }
            _ = try ModelContainer(
                for: ASTRASchema.current,
                migrationPlan: ASTRAMigrationPlan.self,
                configurations: [ModelConfiguration(url: recoveryURL)]
            )
            let metadata = AstraStoreStartupCoordinator.compatibilityMetadata(appInfo: .current)
            try WorkspaceRecoveryService.activateRecoveryStore(at: recoveryURL, compatibility: metadata)
            relaunch(bundleURL: Bundle.main.bundleURL, auditResult: "selected_store_relaunch_scheduled")
        } catch {
            actionError = "The selected store could not be safely activated: \(error.localizedDescription)"
        }
    }

    private func relaunch(bundleURL: URL, auditResult: String) {
        do {
            let command = ApplicationRelauncher.command(
                processID: ProcessInfo.processInfo.processIdentifier,
                destination: bundleURL
            )
            let relauncher = Process()
            relauncher.executableURL = command.executableURL
            relauncher.arguments = command.arguments
            try relauncher.run()
            AppLogger.audit(.dataStoreRecovered, category: "App", fields: ["result": auditResult])
            NSApplication.shared.terminate(nil)
        } catch {
            actionError = "ASTRA could not relaunch: \(error.localizedDescription)"
        }
    }
}
