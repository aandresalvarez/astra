import SwiftUI
import SwiftData
import AppKit
import ASTRAModels
import ASTRAPersistence
import ASTRACore

private let aboutAstraWindowID = "about-astra"

enum AppWindowLayout {
    static let mainMinimumWidth: CGFloat = 900
    static let mainMinimumHeight: CGFloat = 600
    static let mainDefaultWidth: CGFloat = PanelLayoutGeometry.compactPanelMutualExclusionWidth + 80
    static let mainDefaultHeight: CGFloat = 750
}

// MARK: - Window-scoped actions exposed to app menu commands
//
// @FocusedValue is SwiftUI's way for a view inside the focused window to
// publish a closure that app-scene commands (in .commands {}) can call.
// We use it for menu items whose implementation lives on ContentView —
// avoids reaching into NotificationCenter or singletons.

struct NewWorkspaceActionKey: FocusedValueKey {
    typealias Value = () -> Void
}

struct ImportWorkspaceActionKey: FocusedValueKey {
    typealias Value = () -> Void
}

struct ReportProblemActionKey: FocusedValueKey {
    typealias Value = () -> Void
}

extension FocusedValues {
    var newWorkspaceAction: NewWorkspaceActionKey.Value? {
        get { self[NewWorkspaceActionKey.self] }
        set { self[NewWorkspaceActionKey.self] = newValue }
    }

    var importWorkspaceAction: ImportWorkspaceActionKey.Value? {
        get { self[ImportWorkspaceActionKey.self] }
        set { self[ImportWorkspaceActionKey.self] = newValue }
    }

    var reportProblemAction: ReportProblemActionKey.Value? {
        get { self[ReportProblemActionKey.self] }
        set { self[ReportProblemActionKey.self] = newValue }
    }
}

private struct ReportProblemMenuItem: View {
    @FocusedValue(\.reportProblemAction) private var action

    var body: some View {
        Button("Report a Problem…") { action?() }
            .disabled(action == nil)
            .accessibilityIdentifier(FeedbackReportAccessibilityID.reportProblem)
    }
}

/// File-menu item that invokes the focused window's New Workspace action.
/// Grays out when no ContentView is key (e.g. during Settings window
/// focus).
private struct NewWorkspaceMenuItem: View {
    @FocusedValue(\.newWorkspaceAction) private var action

    var body: some View {
        Button("New Workspace…") { action?() }
            .disabled(action == nil)
            .keyboardShortcut("n", modifiers: [.command, .shift])
    }
}

/// File-menu item that invokes the focused window's Import Workspace
/// action. Same pattern as NewWorkspaceMenuItem.
private struct ImportWorkspaceMenuItem: View {
    @FocusedValue(\.importWorkspaceAction) private var action

    var body: some View {
        Button("Import Workspace…") { action?() }
            .disabled(action == nil)
            .keyboardShortcut("i", modifiers: [.command, .shift])
    }
}

/// Owns the main-window command instead of relying on SwiftUI's synthesized
/// `NewItemCommands`. On macOS 26.5 that synthesized command can recursively
/// invalidate the scene graph while restored windows are ordered on screen.
private struct NewMainWindowMenuItem: View {
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("New \(AppChannel.current.displayName) Window") {
            openWindow(id: AppWindowIDs.main)
        }
        .keyboardShortcut("n", modifiers: .command)
    }
}

private struct AboutAstraMenuItem: View {
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("About \(AppChannel.current.displayName)") {
            openWindow(id: aboutAstraWindowID)
        }
    }
}

private struct AboutAstraView: View {
    private let appInfo = AppBuildInfo.current

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
                .padding(.bottom, 24)

            Divider()

            VStack(alignment: .leading, spacing: 22) {
                Text(AstraAboutInfo.tagline)
                    .font(Stanford.body(18).weight(.semibold))
                    .foregroundStyle(Stanford.black)
                    .fixedSize(horizontal: false, vertical: true)

                Text(AstraAboutInfo.summary)
                    .font(Stanford.body(15))
                    .foregroundStyle(Stanford.coolGrey)
                    .lineSpacing(4)
                    .fixedSize(horizontal: false, vertical: true)

                VStack(alignment: .leading, spacing: 12) {
                    Text("What ASTRA helps with")
                        .font(Stanford.caption(12).weight(.bold))
                        .foregroundStyle(Stanford.lagunita)
                        .textCase(.uppercase)

                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(AstraAboutInfo.highlights, id: \.self) { highlight in
                            Label(highlight, systemImage: "checkmark.circle.fill")
                                .font(Stanford.body(14))
                                .foregroundStyle(Stanford.coolGrey)
                                .labelStyle(AboutHighlightLabelStyle())
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Stanford.lagunita.opacity(0.055))
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))

                Text(AstraAboutInfo.supervisionPrinciple)
                    .font(Stanford.body(15).weight(.semibold))
                    .foregroundStyle(Stanford.black)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Stanford.paloAltoGreen.opacity(0.09))
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

                Link(destination: URL(string: AstraAboutInfo.repositoryURLString)!) {
                    Text(AstraAboutInfo.repositoryURLString)
                        .font(Stanford.body(13).weight(.medium))
                        .foregroundStyle(Stanford.lagunita)
                }
            }
            .padding(.vertical, 24)

            HStack {
                Text("Version \(appInfo.version) (\(appInfo.build))")
                    .font(Stanford.caption(12))
                    .foregroundStyle(Stanford.coolGrey)

                Spacer()

                Button("Done") {
                    NSApplication.shared.keyWindow?.close()
                }
                    .buttonStyle(StanfordButtonStyle())
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(32)
        .frame(width: 620)
        .background(Stanford.panelBackground)
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 16) {
            AstraAppIconTile(size: 76)
                .shadow(color: Stanford.black.opacity(0.12), radius: 10, x: 0, y: 6)

            VStack(alignment: .leading, spacing: 7) {
                Text(appInfo.displayName)
                    .font(Stanford.heading(30))
                    .foregroundStyle(Stanford.black)

                Text(AstraAboutInfo.fullName)
                    .font(Stanford.body(14).weight(.medium))
                    .foregroundStyle(Stanford.coolGrey)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

private struct AboutHighlightLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        // `.top` (not `.firstTextBaseline`): a baseline-aligned HStack that can hold selectable
        // `Text` live-locks SwiftUI's layout engine. Keep `.top`. See MarkdownTextView in TaskMainView.
        HStack(alignment: .top, spacing: 8) {
            configuration.icon
                .font(Stanford.ui(12, weight: .semibold))
                .foregroundStyle(Stanford.lagunita)
                .frame(width: 14)

            configuration.title
        }
    }
}

/// Runs the app's AppKit/NSApplication setup at the correct lifecycle point.
/// These calls must NOT run in `ASTRAApp.init()`: accessing
/// `NSApplication.shared` from the SwiftUI App initializer forces AppKit to
/// bootstrap before the normal launch sequence, and that premature subsystem
/// init (menu bar → NSWorkspace → WindowServer) probes TCC services — which
/// surfaced spurious Photos / Music / Input-Monitoring prompts at launch. By
/// the time `applicationDidFinishLaunching` fires, SwiftUI has already
/// bootstrapped NSApplication through the normal path, so these are
/// side-effect-free.
@MainActor
final class ASTRAAppDelegate: NSObject, NSApplicationDelegate {
    weak var runtimeController: AppRuntimeController?
    /// Supplied by the scene once the main window appears. Only used to reach
    /// the main context for the termination export drain.
    var modelContainer: ModelContainer?
    private var isDrainingForTermination = false

    static func requiresTerminationDrain(for queue: TaskQueue) -> Bool {
        queue.hasProcessingLoop
            || queue.isStopping
            || queue.activeCount > 0
            || queue.ownedCoroutineCount > 0
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Foreground the app (matters when launched from a terminal via
        // `swift run`; a no-op for a normally-activated .app bundle).
        NSApp.setActivationPolicy(.regular)
        let resourceBundle = AstraResourceBundle.current
        let iconResourceName = AppChannel.current == .development ? "AppIconDev" : "AppIcon"
        if let iconURL = resourceBundle.url(forResource: iconResourceName, withExtension: "icns")
            ?? resourceBundle.url(forResource: "AppIcon", withExtension: "icns")
            ?? Bundle.main.url(forResource: iconResourceName, withExtension: "icns")
            ?? Bundle.main.url(forResource: "AppIcon", withExtension: "icns"),
           let icon = NSImage(contentsOf: iconURL) {
            NSApp.applicationIconImage = icon
        }
        NSApp.activate(ignoringOtherApps: true)
        // Runs before the rest of this function's bookkeeping: a production
        // copy outside Applications becomes the guided installer, then quits
        // and relaunches the installed copy. Placed after activation so the
        // installer is foregrounded with ASTRA's real icon already set.
        ApplicationInstallationCoordinator.presentIfNeeded()
        // The main run loop exists by now, which is all this needs. It has to
        // be running before the first freeze to be worth anything, and a freeze
        // is exactly when nothing else in the app is able to report.
        MainThreadStallMonitor.shared.start()
        AppLogger.audit(.appActivated, category: "App")
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // Not again while the tasks of a quit that was allowed are stopped.
        guard isDrainingForTermination || WorkspaceUnsavedWork.allowsQuitting(modelContext: modelContainer?.mainContext)
        else { return .terminateCancel }
        let needsRuntimeDrain = runtimeController.map { Self.requiresTerminationDrain(for: $0.taskQueue) } ?? false
        guard needsRuntimeDrain || TaskForkCreationCoordinator.hasActiveForks else {
            prepareForImmediateTermination()
            return .terminateNow
        }
        guard !isDrainingForTermination else { return .terminateLater }
        isDrainingForTermination = true
        Task { @MainActor in
            await TaskForkCreationCoordinator.cancelAndDrain()
            let cancellationIsDurable = await runtimeController?.shutdown() ?? true
            if !cancellationIsDurable { self.isDrainingForTermination = false }
            if cancellationIsDurable { self.prepareForImmediateTermination() }
            sender.reply(toApplicationShouldTerminate: cancellationIsDurable)
        }
        return .terminateLater
    }

    /// Last durable write before the process goes away. Workspace mirror
    /// exports (read state, canvas item preferences, pack settings, workspace
    /// detail edits) are debounced 600 ms behind their SwiftData save, so a
    /// quit inside that window would otherwise leave `.astra-workspace.json`
    /// describing state the user already changed - and a later import or
    /// recovery from that mirror would restore the stale value.
    ///
    /// Bounded: `flushAllPendingExports` writes only the workspaces that still
    /// have a pending debounce (at most one entry each), never the full
    /// workspace list, so termination cannot hang behind a fan-out.
    /// Called from every path that actually lets the app quit.
    func prepareForImmediateTermination() {
        guard let modelContainer else { return }
        let flushed = WorkspacePersistenceCoordinator.flushAllPendingExports(
            modelContext: modelContainer.mainContext
        )
        guard flushed > 0 else { return }
        AppLogger.audit(.workspaceExported, category: "Persistence", fields: [
            "result": "flushed_on_terminate",
            "workspace_count": String(flushed)
        ], level: .info)
    }
}

private final class StoreLeaseHolder: ObservableObject {
    let lease: PersistentStoreLease?

    init(lease: PersistentStoreLease?) {
        self.lease = lease
    }
}

enum AstraStoreStartupCoordinator {
    struct Result {
        let modelContainer: ModelContainer
        let lease: PersistentStoreLease?
        let blocker: PersistentStoreRecoveryBlocker?
        /// Set when ASTRA set a store aside by itself and opened a new one.
        var notice: PersistentStoreRecoveryNotice? = nil
    }

    static func start(isUITesting: Bool, appInfo: AppBuildInfo) -> Result {
        guard !isUITesting else {
            return Result(modelContainer: inMemoryContainer(), lease: nil, blocker: nil)
        }

        let effectiveChannel = AppChannel.current
        guard LinkedAppChannelIdentity.matches(effectiveChannel: effectiveChannel) else {
            AppLogger.audit(.dataStoreSelected, category: "App", fields: [
                "result": "blocked_linked_channel_mismatch",
                "bundle_channel": appInfo.channelRawValue,
                "effective_channel": effectiveChannel.rawValue,
                "linked_channel": LinkedAppChannelIdentity.marker
            ], level: .error)
            return blocked(PersistentStoreRecoveryPolicy.channelMismatchBlocker(channel: appInfo.channelRawValue))
        }

        do {
            try WorkspaceRecoveryService.preparePersistentStoreDirectory()
        } catch {
            AppLogger.audit(.dataStoreSelected, category: "App", fields: [
                "result": "blocked_store_directory_preparation_failed",
                "error_type": String(describing: type(of: error))
            ], level: .error)
            return blocked(PersistentStoreRecoveryPolicy.storeDirectoryBlocker(
                channel: appInfo.channelRawValue,
                errorType: String(describing: type(of: error))
            ))
        }
        let owner = PersistentStoreLease.OwnerMetadata(
            channel: appInfo.channelRawValue,
            version: appInfo.version,
            build: appInfo.build
        )
        let lease: PersistentStoreLease
        do {
            lease = try PersistentStoreLease.acquire(
                at: WorkspaceRecoveryService.storeLeaseURL,
                owner: owner
            )
        } catch PersistentStoreLease.AcquisitionError.alreadyOwned {
            let recordedOwner = PersistentStoreLease.recordedOwner(at: WorkspaceRecoveryService.storeLeaseURL)
            let detail: String
            if let recordedOwner {
                detail = "The store is already owned by PID \(recordedOwner.processID), \(recordedOwner.executablePath), version \(recordedOwner.version) (\(recordedOwner.build))."
            } else {
                detail = "Another ASTRA process already owns this channel's store."
            }
            AppLogger.audit(.dataStoreSelected, category: "App", fields: [
                "result": "blocked_store_lease_held"
            ], level: .warning)
            return blocked(PersistentStoreRecoveryPolicy.leaseHeldBlocker(ownerDescription: detail))
        } catch {
            AppLogger.audit(.dataStoreSelected, category: "App", fields: [
                "result": "blocked_store_lease_failed",
                "error_type": String(describing: type(of: error))
            ], level: .error)
            return blocked(PersistentStoreRecoveryPolicy.leaseFailedBlocker(
                channel: appInfo.channelRawValue,
                errorType: String(describing: type(of: error))
            ))
        }

        var storeURL: URL
        do {
            storeURL = try WorkspaceRecoveryService.preparePersistentStoreURL()
        } catch {
            AppLogger.audit(.dataStoreSelected, category: "App", fields: [
                "result": "blocked_store_preparation_failed",
                "error_type": String(describing: type(of: error))
            ], level: .error)
            // With the pointer unusable, the last active store isn't known:
            // `storeURL` falls back to the original store, which may be older
            // than the mirrors. Nothing is exported from it, and the notice
            // shows the stores folder rather than guess which one it was.
            if PersistentStoreAutomaticNewStorePolicy.startsNewStore(afterPreparationFailure: error),
               let recovered = startNewStoreAutomatically(
                replacing: WorkspaceRecoveryService.storeGenerationDirectory,
                reason: "store_preparation_failed",
                exportsReadableWorkspaces: false,
                lease: lease,
                appInfo: appInfo
            ) {
                return recovered
            }
            return blocked(PersistentStoreRecoveryPolicy.storePreparationBlocker(
                channel: appInfo.channelRawValue,
                errorType: String(describing: type(of: error)),
                holdsStoreLease: true
            ), lease: lease)
        }

        switch migrateOrphanedV12IfNeeded(storeURL: storeURL, appInfo: appInfo) {
        case .continueOpening(let selectedStoreURL):
            storeURL = selectedStoreURL
        case .blocked:
            return blocked(PersistentStoreRecoveryPolicy.orphanedV12Blocker(
                channel: appInfo.channelRawValue,
                holdsStoreLease: true
            ), lease: lease)
        }
        let hasPendingLegacyStoreMigration = WorkspaceRecoveryService.hasPendingLegacyStoreMigration
        let compatibility = PersistentStoreCompatibilityService.assess(
            storeURL: storeURL,
            latestSupportedSchemaVersion: appInfo.schemaVersion
        )
        if case .requiresNewerReader(let requiredSchemaVersion) = compatibility {
            let candidate = appInfo.channelRawValue == "dev" ? CompatibleASTRABuildRegistry.compatibleBuild(
                requiredSchemaVersion: requiredSchemaVersion,
                channel: appInfo.channelRawValue,
                excludingBundlePath: Bundle.main.bundleURL.standardizedFileURL.path
            ) : nil
            AppLogger.audit(.dataStoreRecovered, category: "App", fields: [
                "stage": "compatibility_preflight",
                "decision": "requires_newer_reader",
                "required_schema": String(requiredSchemaVersion),
                "supported_schema": String(appInfo.schemaVersion),
                "compatible_build_found": String(candidate != nil)
            ], level: .warning)
            return Result(
                modelContainer: inMemoryContainer(),
                lease: lease,
                blocker: PersistentStoreRecoveryPolicy.incompatibleBlocker(
                    requiredSchemaVersion: requiredSchemaVersion,
                    supportedSchemaVersion: appInfo.schemaVersion,
                    channel: appInfo.channelRawValue,
                    compatibleBundlePath: candidate?.bundlePath
                )
            )
        }
        var writtenBySameSchema = false
        if case .compatible(let storeSchemaVersion) = compatibility {
            writtenBySameSchema = storeSchemaVersion == appInfo.schemaVersion
        }
        let configuration = ModelConfiguration(url: storeURL)
        do {
            let container = try makePersistentContainerWithContentionRetry(configuration: configuration) {
                // A store another schema wrote may migrate as it opens; the
                // indexes SwiftData does not know must be out of its way first.
                // A drop that cannot run stops this try with its SQLite error.
                if !writtenBySameSchema { try PersistentStoreSearchIndexes.drop(at: storeURL) }
            }
            repairLegacyValuesIfNeeded(at: storeURL, build: appInfo.build)
            PersistentStoreSearchIndexes.ensureAtLaunch(at: storeURL, build: appInfo.build, defaults: .standard)
            let metadata = compatibilityMetadata(appInfo: appInfo)
            do {
                try PersistentStoreCompatibilityService.writeMetadata(metadata, for: storeURL)
                try CompatibleASTRABuildRegistry.registerCurrentBuild(appInfo: appInfo)
            } catch {
                AppLogger.audit(.dataStoreSelected, category: "App", fields: [
                    "result": "compatibility_metadata_write_failed",
                    "error_type": String(describing: type(of: error))
                ], level: .warning)
            }
            AppLogger.audit(.dataStoreSelected, category: "App", fields: [
                "result": "model_container_created",
                "store_generation": WorkspaceRecoveryService.storeGeneration
            ])
            WorkspaceRecoveryService.markStoreGenerationEstablished()
            return Result(modelContainer: container, lease: lease, blocker: nil)
        } catch {
            return recoverOrBlock(
                from: error,
                sourceStoreURL: storeURL,
                lease: lease,
                canRecoverLegacyMigration: hasPendingLegacyStoreMigration,
                appInfo: appInfo
            )
        }
    }

    private static func repairLegacyValuesIfNeeded(at storeURL: URL, build: String) {
        guard UserDefaults.standard.string(forKey: AppStorageKeys.completedLegacyStoreRepairBuild) != build else {
            return
        }
        WorkspaceRecoveryService.repairLegacyStoreValues(at: storeURL)
        UserDefaults.standard.set(build, forKey: AppStorageKeys.completedLegacyStoreRepairBuild)
    }

    private enum OrphanedV12StartupOutcome {
        case continueOpening(URL)
        case blocked
    }

    private static func migrateOrphanedV12IfNeeded(
        storeURL: URL,
        appInfo: AppBuildInfo,
        fileManager: FileManager = .default
    ) -> OrphanedV12StartupOutcome {
        guard fileManager.fileExists(atPath: storeURL.path) else {
            return .continueOpening(storeURL)
        }

        let migrationShape: PersistentStoreKnownShape
        switch OrphanedV12StoreMigrator.migrationProbe(storeURL: storeURL) {
        case .notRequired:
            return .continueOpening(storeURL)
        case .unavailable(let errorType):
            AppLogger.audit(.dataStoreRecovered, category: "App", fields: [
                "result": "orphaned_v12_probe_unavailable",
                "error_type": errorType,
                "store_generation": WorkspaceRecoveryService.storeGeneration
            ], level: .warning)
            return .continueOpening(storeURL)
        case .required(let shape):
            migrationShape = shape
        }

        do {
            let recoveryURL = try WorkspaceRecoveryService.makeRecoveryStoreURL()
            let report = try OrphanedV12StoreMigrator.migrateCopy(
                from: storeURL,
                to: recoveryURL
            )
            let metadata = compatibilityMetadata(appInfo: appInfo)
            try WorkspaceRecoveryService.activateRecoveryStore(
                at: report.destinationStoreURL,
                compatibility: metadata
            )
            AppLogger.audit(.dataStoreRecovered, category: "App", fields: [
                "result": "orphaned_v12_migrated",
                "source_schema": "12",
                "source_shape": report.sourceShapeRaw,
                "destination_schema": String(ASTRASchema.currentVersion),
                "preserved_rows": String(report.preservedRowCounts.values.reduce(0, +)),
                "store_generation": WorkspaceRecoveryService.storeGeneration
            ])
            return .continueOpening(report.destinationStoreURL)
        } catch {
            AppLogger.audit(.dataStoreRecovered, category: "App", fields: [
                "result": "orphaned_v12_migration_blocked",
                "source_shape": migrationShape.auditValue,
                "error_type": String(describing: type(of: error)),
                "store_generation": WorkspaceRecoveryService.storeGeneration
            ], level: .error)
            return .blocked
        }
    }

    private static func recoverOrBlock(
        from error: Error,
        sourceStoreURL: URL,
        lease: PersistentStoreLease,
        canRecoverLegacyMigration: Bool,
        appInfo: AppBuildInfo
    ) -> Result {
        let decision = PersistentStoreOpenFailurePolicy.decision(for: error)
        var failureFields = PersistentStoreOpenFailurePolicy.diagnosticFields(for: error)
        failureFields.merge([
            "stage": "model_container_failed",
            "decision": String(describing: decision),
            "error_type": String(describing: type(of: error))
        ]) { _, new in new }
        AppLogger.audit(.dataStoreRecovered, category: "App", fields: failureFields, level: .warning)

        if canRecoverLegacyMigration,
           PersistentStoreOpenFailurePolicy.permitsFreshStoreForLegacyMigration(decision) {
            AppLogger.audit(.dataStoreRecovered, category: "App", fields: [
                "result": "legacy_store_recovery_authorized",
                "open_decision": String(describing: decision),
                "store_generation": WorkspaceRecoveryService.storeGeneration
            ], level: .warning)
        }

        if PersistentStoreAutomaticNewStorePolicy.startsNewStore(
               afterOpenFailure: decision, legacyMigrationPending: canRecoverLegacyMigration),
           let recovered = startNewStoreAutomatically(
               replacing: sourceStoreURL,
               reason: "store_open_failed",
               exportsReadableWorkspaces: true,
               lease: lease,
               appInfo: appInfo
           ) {
            return recovered
        }

        guard decision == .verifiedCorruption else {
            let blocker: PersistentStoreRecoveryBlocker
            switch decision {
            case .incompatibleNewerSchema:
                // SwiftData can erase Core Data's model-version detail while
                // wrapping the open error. Re-read the store metadata through
                // the non-attaching compatibility boundary before falling back
                // to the next schema version.
                let compatibility = PersistentStoreCompatibilityService.assess(
                    storeURL: sourceStoreURL,
                    latestSupportedSchemaVersion: appInfo.schemaVersion
                )
                let requiredSchemaVersion = PersistentStoreRecoveryPolicy.requiredSchemaVersion(
                    afterOpenFailure: compatibility,
                    supportedSchemaVersion: appInfo.schemaVersion
                )
                let candidate = appInfo.channelRawValue == "dev" ? CompatibleASTRABuildRegistry.compatibleBuild(
                    requiredSchemaVersion: requiredSchemaVersion,
                    channel: appInfo.channelRawValue,
                    excludingBundlePath: Bundle.main.bundleURL.standardizedFileURL.path
                ) : nil
                blocker = PersistentStoreRecoveryPolicy.incompatibleBlocker(
                    requiredSchemaVersion: requiredSchemaVersion,
                    supportedSchemaVersion: appInfo.schemaVersion,
                    channel: appInfo.channelRawValue,
                    compatibleBundlePath: candidate?.bundlePath
                )
            case .transientContention:
                blocker = PersistentStoreRecoveryPolicy.contentionBlocker()
            case .blockedUnknown, .verifiedCorruption:
                blocker = PersistentStoreRecoveryPolicy.unknownOpenFailureBlocker(
                    channel: appInfo.channelRawValue,
                    diagnostics: PersistentStoreOpenFailurePolicy.diagnosticFields(for: error)
                )
            }
            return Result(modelContainer: inMemoryContainer(), lease: lease, blocker: blocker)
        }

        do {
            _ = try WorkspaceRecoveryService.preserveReadableStoreBeforeRecovery(at: sourceStoreURL)
            var result = createFreshRecoveryStore(lease: lease, appInfo: appInfo)
            if result.blocker == nil {
                announce(PersistentStoreRecoveryNotice(
                    previousStorePath: sourceStoreURL.path, reason: "store_damaged"), in: &result)
            }
            return result
        } catch {
            AppLogger.audit(.dataStoreRecovered, category: "App", fields: [
                "stage": "recovery_store_failed",
                "error_type": String(describing: type(of: error))
            ], level: .error)
            return Result(
                modelContainer: inMemoryContainer(),
                lease: lease,
                blocker: PersistentStoreRecoveryPolicy.recoveryFailedBlocker(
                    channel: appInfo.channelRawValue,
                    errorType: String(describing: type(of: error))
                )
            )
        }
    }

    /// A store ASTRA can't open, or can't find through its pointer, is kept
    /// exactly where it is and a new one is opened instead, at most once an
    /// hour (`PersistentStoreAutomaticNewStorePolicy`). This launch's workspace
    /// recovery then rebuilds workspaces and tasks from the folder mirrors,
    /// which live outside the store. Only a store known to be the active one
    /// may refresh those mirrors first (`exportsReadableWorkspaces`): an older
    /// store would overwrite newer mirrors. An interrupted plugin change bound
    /// to the old store keeps it (`PluginOperationJournals`). Nil when it
    /// isn't allowed or doesn't work: the caller shows its screen.
    private static func startNewStoreAutomatically(
        replacing previousStoreURL: URL,
        reason: String,
        exportsReadableWorkspaces: Bool,
        lease: PersistentStoreLease,
        appInfo: AppBuildInfo,
        hasStoreBoundJournals: () -> Bool = { PluginOperationJournals.hasPending() }
    ) -> Result? {
        guard !hasStoreBoundJournals() else {
            AppLogger.audit(.dataStoreRecovered, category: "App", fields: [
                "result": "automatic_new_store_skipped",
                "reason": reason,
                "skip_reason": "plugin_operations_pending"
            ], level: .warning)
            return nil
        }
        let now = Date()
        guard PersistentStoreAutomaticNewStorePolicy.allows(
            lastAutomaticNewStore: AutomaticStoreRecoveryRecord.last()?.recordedAt,
            now: now
        ) else {
            AppLogger.audit(.dataStoreRecovered, category: "App", fields: [
                "result": "automatic_new_store_skipped",
                "reason": reason,
                "skip_reason": "recent_automatic_new_store"
            ], level: .warning)
            return nil
        }
        guard AutomaticStoreRecoveryRecord.record(.init(
            recordedAt: now, previousStorePath: previousStoreURL.path, reason: reason
        )) else {
            AppLogger.audit(.dataStoreRecovered, category: "App", fields: [
                "result": "automatic_new_store_skipped",
                "reason": reason,
                "skip_reason": "record_unwritable"
            ], level: .warning)
            return nil
        }
        // Best effort: refresh the folder mirrors from whatever of the active
        // store is still readable, and keep a copy of it.
        if exportsReadableWorkspaces, FileManager.default.fileExists(atPath: previousStoreURL.path) {
            _ = try? WorkspaceRecoveryService.preserveReadableStoreBeforeRecovery(at: previousStoreURL)
        }
        var result = createFreshRecoveryStore(lease: lease, appInfo: appInfo)
        guard result.blocker == nil else { return nil }
        AppLogger.audit(.dataStoreRecovered, category: "App", fields: [
            "result": "automatic_new_store_started",
            "reason": reason,
            "store_generation": WorkspaceRecoveryService.storeGeneration
        ], level: .warning)
        announce(PersistentStoreRecoveryNotice(previousStorePath: previousStoreURL.path, reason: reason), in: &result)
        return result
    }

    /// Shows the notice this launch and keeps it for later ones until it is
    /// dismissed (`PendingStoreRecoveryNotice`).
    private static func announce(_ notice: PersistentStoreRecoveryNotice, in result: inout Result) {
        result.notice = notice
        if !PendingStoreRecoveryNotice.save(notice) {
            AppLogger.audit(.dataStoreRecovered, category: "App", fields: [
                "result": "store_recovery_notice_unsaved",
                "reason": notice.reason
            ], level: .warning)
        }
    }

    private static func createFreshRecoveryStore(lease: PersistentStoreLease, appInfo: AppBuildInfo) -> Result {
        do {
            let recoveryStoreURL = try WorkspaceRecoveryService.makeRecoveryStoreURL()
            let recoveryContainer = try makePersistentContainer(
                configuration: ModelConfiguration(url: recoveryStoreURL)
            )
            guard WorkspaceRecoveryService.sqliteIntegrityIsValid(at: recoveryStoreURL) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            let metadata = compatibilityMetadata(appInfo: appInfo)
            try WorkspaceRecoveryService.activateRecoveryStore(at: recoveryStoreURL, compatibility: metadata)
            try? CompatibleASTRABuildRegistry.registerCurrentBuild(appInfo: appInfo)
            AppLogger.audit(.dataStoreRecovered, category: "App", fields: [
                "result": "recovery_store_created",
                "store_generation": WorkspaceRecoveryService.storeGeneration
            ])
            return Result(modelContainer: recoveryContainer, lease: lease, blocker: nil)
        } catch {
            AppLogger.audit(.dataStoreRecovered, category: "App", fields: [
                "stage": "recovery_store_failed",
                "error_type": String(describing: type(of: error))
            ], level: .error)
            return Result(
                modelContainer: inMemoryContainer(),
                lease: lease,
                blocker: PersistentStoreRecoveryPolicy.recoveryFailedBlocker(
                    channel: appInfo.channelRawValue,
                    errorType: String(describing: type(of: error))
                )
            )
        }
    }

    private static func makePersistentContainer(configuration: ModelConfiguration) throws -> ModelContainer {
        try ModelContainer(
            for: ASTRASchema.current,
            migrationPlan: ASTRAMigrationPlan.self,
            configurations: [configuration]
        )
    }

    /// `beforeEachOpen` runs before every try, and its error stands for that
    /// try's: contention is retried, anything else is thrown without opening.
    static func makePersistentContainerWithContentionRetry(
        configuration: ModelConfiguration,
        beforeEachOpen: () throws -> Void = {}
    ) throws -> ModelContainer {
        var retryIndex = 0
        while true {
            do {
                try beforeEachOpen()
                return try makePersistentContainer(configuration: configuration)
            } catch {
                guard PersistentStoreOpenFailurePolicy.decision(for: error) == .transientContention,
                      retryIndex < PersistentStoreRetryPolicy.contentionDelays.count else {
                    throw error
                }
                let delay = PersistentStoreRetryPolicy.contentionDelays[retryIndex]
                retryIndex += 1
                AppLogger.audit(.dataStoreRecovered, category: "App", fields: [
                    "stage": "contention_retry",
                    "attempt": String(retryIndex),
                    "delay_ms": String(Int(delay * 1_000))
                ], level: .warning)
                Thread.sleep(forTimeInterval: delay)
            }
        }
    }

    static func compatibilityMetadata(appInfo: AppBuildInfo) -> PersistentStoreCompatibilityMetadata {
        PersistentStoreCompatibilityMetadata(
            schemaVersion: appInfo.schemaVersion,
            minimumReaderSchemaVersion: appInfo.schemaVersion,
            channel: appInfo.channelRawValue,
            appVersion: appInfo.version,
            appBuild: appInfo.build,
            gitCommit: appInfo.gitCommit,
            bundlePath: Bundle.main.bundleURL.standardizedFileURL.path
        )
    }

    private static func inMemoryContainer() -> ModelContainer {
        do {
            return try ModelContainer(for: ASTRASchema.current, configurations: [ModelConfiguration(isStoredInMemoryOnly: true)])
        } catch {
            fatalError("Could not create ASTRA's in-memory blocked-startup container: \(error)")
        }
    }

    /// A blocker found after the lease was taken keeps it, so only this
    /// process can act on the store (a new store beside it included).
    private static func blocked(_ blocker: PersistentStoreRecoveryBlocker, lease: PersistentStoreLease? = nil) -> Result {
        Result(modelContainer: inMemoryContainer(), lease: lease, blocker: blocker)
    }
}

public struct ASTRAApp: App {
    public let modelContainer: ModelContainer
    @NSApplicationDelegateAdaptor(ASTRAAppDelegate.self) private var appDelegate
    @StateObject private var storeLeaseHolder: StoreLeaseHolder
    @StateObject private var appUpdateController = AppUpdateController()
    @StateObject private var appSettings = AppSettingsSnapshotStore()
    @StateObject private var feedbackRouter = FeedbackReportRouter()
    @StateObject private var feedbackCrashOfferService = FeedbackCrashOfferService()
    @State private var runtime = AppRuntimeController()
    @State private var folderAccess = StartupFolderAccessGate()
    /// Shown once when this launch set a store aside by itself.
    @State private var storeRecoveryNotice: PersistentStoreRecoveryNotice?
    private let startupBlocker: PersistentStoreRecoveryBlocker?

    public init() {
        LaunchDiagnosticClock.markLaunch()
        // Must run before any code constructs a WorkspaceExecutionEnvironment
        // with credential projections or reads TaskRoleProfile.runtime — see
        // RuntimeSeamRegistration.swift.
        RuntimeSeamRegistration.registerAll()
        // The person's plugin source store, from here on only: the test
        // bootstrap runs `registerAll()` but never this.
        PluginSourceStore.launchedApp()
        // At most one store copy per five minutes for the workspace mirrors;
        // the test bootstrap never calls this, so suites stay unpaced.
        WorkspaceMirrorCapturePacing.launchedApp()

        // A production bundle outside Applications is an installer launcher,
        // not a normal ASTRA session. Give SwiftUI an in-memory container so
        // scene construction remains valid, but return before logs, bundled
        // tools, migrations, leases, or the user's production store are
        // touched. The app delegate presents the modal installer immediately
        // after AppKit finishes launching.
        if ApplicationInstallationCoordinator.isInstallerOnlyLaunch {
            StanfordFontRegistrar.registerBundledFonts(bundle: AstraResourceBundle.current)
            let startup = AstraStoreStartupCoordinator.start(
                isUITesting: true,
                appInfo: AppBuildInfo.current
            )
            modelContainer = startup.modelContainer
            startupBlocker = nil
            _storeLeaseHolder = StateObject(wrappedValue: StoreLeaseHolder(lease: nil))
            return
        }

        var defaults = LoggingPreferences.registeredDefaults
        defaults[AppLogger.sensitiveModeKey] = true
        UserDefaults.standard.register(defaults: defaults)
        // Rotate logs if needed
        AppLogger.rotateIfNeeded()
        let appInfo = AppBuildInfo.current
        AppLogger.audit(.appStarted, category: "App", fields: [
            "channel": appInfo.channelRawValue,
            "version": appInfo.version,
            "build": appInfo.build,
            "git_commit": appInfo.gitCommit,
            "build_date": appInfo.buildDate,
            "bundle_path": appInfo.bundlePath,
            "executable_path": appInfo.executablePath,
            "linked_channel": LinkedAppChannelIdentity.marker,
            "app_intents": AstraAppShortcutRegistration.binaryMarker
        ], fieldMaxLength: 120)
        // AppKit/NSApplication setup (activation policy, dock icon, foreground
        // activation, App Shortcuts) is deferred to ASTRAAppDelegate's
        // applicationDidFinishLaunching. Touching NSApplication.shared *here*,
        // inside the SwiftUI App initializer, forces AppKit to bootstrap
        // prematurely — before the normal launch sequence — and that early
        // subsystem init (menu bar → NSWorkspace → WindowServer) probes TCC
        // services, which surfaced spurious Photos / Music / Input-Monitoring
        // permission prompts at launch. Fonts are CoreText-only, so they stay.
        let resourceBundle = AstraResourceBundle.current
        StanfordFontRegistrar.registerBundledFonts(bundle: resourceBundle)

        BundledToolInstaller.installBundledTools(bundle: resourceBundle)

        let isUITesting = ProcessInfo.processInfo.arguments.contains(where: { $0.hasPrefix("--uitesting") })
        let skipWorkspaceRecovery = ProcessInfo.processInfo.arguments.contains("--skip-workspace-recovery") ||
            ["1", "true", "yes"].contains(
                ProcessInfo.processInfo.environment["ASTRA_SKIP_WORKSPACE_RECOVERY"]?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .lowercased()
            )
        let startup = AstraStoreStartupCoordinator.start(isUITesting: isUITesting, appInfo: appInfo)
        modelContainer = startup.modelContainer
        startupBlocker = startup.blocker ?? (isUITesting ? nil : PluginSourceOperationRecovery.startupBlocker(modelContext: startup.modelContainer.mainContext))
        _storeLeaseHolder = StateObject(wrappedValue: StoreLeaseHolder(lease: startup.lease))
        _storeRecoveryNotice = State(initialValue: isUITesting ? nil : startup.notice ?? PendingStoreRecoveryNotice.load())

        Task.detached(priority: .utility) {
            StartupDiagnosticsService.record(
                stage: startup.blocker == nil ? "model_container_ready" : "model_container_blocked",
                isUITesting: isUITesting,
                skipWorkspaceRecovery: skipWorkspaceRecovery,
                persistentStoreURL: isUITesting ? nil : WorkspaceRecoveryService.existingPersistentStoreURL(),
                modelContainerResult: startup.blocker == nil ? "created" : "blocked"
            )
        }
        if isUITesting {
            AppLogger.audit(.dataStoreSelected, category: "App", fields: ["mode": "ui-testing"])
        } else if let persistentStoreURL = WorkspaceRecoveryService.existingPersistentStoreURL() {
            AppLogger.audit(.dataStoreSelected, category: "App", fields: [
                "mode": "persistent",
                "store": persistentStoreURL.lastPathComponent,
                "store_generation": WorkspaceRecoveryService.storeGeneration
            ])
        }
        if startupBlocker == nil {
            if !isUITesting {
                LegacyWorkspaceCanvasItemPreferenceMigration.migrate(modelContainer: modelContainer)
                PluginActivationMigration.migrateIfNeeded(modelContext: modelContainer.mainContext)
            }
            StartupCredentialMigrationService.schedule(modelContainer: modelContainer)
        }
    }

    /// Guards `runDeferredStartupWork` so post-launch chores run once per
    /// process even though `ContentView` (the WindowGroup root) can appear
    /// more than once. MainActor-isolated; only touched from that method.
    @MainActor private static var hasRunDeferredStartupWork = false

    /// Post-launch chores that used to run synchronously inside `init()` before
    /// the first frame. Invoked from `ContentView` once the window is on screen
    /// so capability sync, definition repair, the one-time Skill migrations, and
    /// orphaned-run recovery never delay launch. Idempotent and run-once.
    @MainActor
    public static func runDeferredStartupWork(modelContext: ModelContext) {
        guard !hasRunDeferredStartupWork else { return }
        hasRunDeferredStartupWork = true

        let isUITesting = ProcessInfo.processInfo.arguments.contains(where: { $0.hasPrefix("--uitesting") })
        guard !isUITesting else { return }
        let skipWorkspaceRecovery = ProcessInfo.processInfo.arguments.contains("--skip-workspace-recovery") ||
            ["1", "true", "yes"].contains(
                ProcessInfo.processInfo.environment["ASTRA_SKIP_WORKSPACE_RECOVERY"]?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .lowercased()
            )

        do {
            let result = try FeedbackPreparationStagingReconciler().reconcileAbandonedPackages()
            if result.removedPackageCount > 0 {
                AppLogger.info(
                    "Removed \(result.removedPackageCount) abandoned feedback staging package(s)",
                    category: "Diagnostics"
                )
            }
            if result.unsafePackageCount > 0 || result.failedPackageCount > 0 {
                AppLogger.error(
                    "Feedback staging reconciliation incomplete unsafe=\(result.unsafePackageCount) failed=\(result.failedPackageCount)",
                    category: "Diagnostics"
                )
            }
        } catch {
            AppLogger.error("Feedback staging reconciliation could not inspect its trusted root", category: "Diagnostics")
        }

        do {
            let recovered = try FeedbackOutboxService(
                modelContainer: modelContext.container,
                storageRoot: FeedbackReportStoragePaths.root
            ).recoverInterruptedAdoptions()
            if recovered > 0 {
                AppLogger.info(
                    "Recovered \(recovered) interrupted feedback package adoption(s)",
                    category: "Diagnostics"
                )
            }
        } catch {
            AppLogger.error(
                "Interrupted feedback package adoption recovery failed safely",
                category: "Diagnostics"
            )
        }

        // A workspace deletion a quit interrupted keeps its mirror out of the
        // recovery below and is settled once that recovery has run, so the
        // workspaces it rebuilds count as owners of shared credentials. A
        // launch that skips recovery, or meets an unreadable record, settles
        // nothing: the owners it would have rebuilt are unknown, so the
        // records wait for a launch that recovers.
        WorkspaceRecoveryTrust.set(.pending)
        let deletionStore = WorkspaceDeletionCleanupStore(for: modelContext)
        let unsettledDeletionMirrors = deletionStore.pendingMirrorPaths()
        let unsettledDeletionMirrorIDs = deletionStore.pendingMirrorIdentities()
        if unsettledDeletionMirrors == nil || unsettledDeletionMirrorIDs == nil {
            AppLogger.audit(.workspaceRecoveryFailed, category: "Persistence", fields: [
                "operation": "recover_workspaces", "reason": "deletion_record_unreadable"
            ], level: .error)
        }
        if !skipWorkspaceRecovery, let unsettledDeletionMirrors, let unsettledDeletionMirrorIDs {
            // A store rebuilt from workspace mirrors imports its runs after
            // the settling below, so what it imported in flight is settled
            // again as soon as it lands, before snapshot recovery compares it.
            // Worktree cleanup, interrupted creations, and connector credential
            // cleanup read owners from the store too, so while any is pending
            // recovery scans for mirrors.
            let worktreeCleanup = TaskWorktreeCleanupStore()
            // An outbox that can't be listed counts as pending.
            let connectorCleanup = ConnectorCredentialCleanupStore(for: modelContext).map { outbox in
                outbox.pending().map { !$0.records.isEmpty || !$0.complete } ?? true
            } ?? false
            let pendingWorktreeCleanup = ((try? worktreeCleanup.pendingURLs()).map { !$0.isEmpty } ?? true)
                || ((try? worktreeCleanup.ownership.creationJournal.pendingURLs()).map { !$0.isEmpty } ?? true)
                || connectorCleanup
                || ConnectorCredentialGenerationJournal.requiresRecoveryScan(modelContext: modelContext)
                || SkillCredentialGenerationJournal.requiresRecoveryScan(modelContext: modelContext)
                // A former built-in's leftover activation is retired by the
                // cleanup chain, which only runs after a trusted recovery.
                || !RetiredBuiltInActivationCleanup.pendingIDs(modelContext: modelContext).isEmpty
            // Every folder a mirror was written into is probed too, wherever
            // it is. The store's own workspaces are recorded first, so ones
            // imported before the registry existed are covered from now on.
            // One that can't be recorded leaves the registry incomplete, so
            // this launch's recovery isn't trusted.
            let mirrorRegistry = WorkspaceMirrorRegistry(for: modelContext)
            let storedFolders = (try? modelContext.fetch(FetchDescriptor<Workspace>())).map { $0.map(\.primaryPath) }
            let registryComplete = storedFolders.map { mirrorRegistry?.register($0) ?? true } ?? false
            let recovery = WorkspaceRecoveryService.recoverMissingWorkspacesAfterLaunch(
                modelContext: modelContext,
                excludingConfigFiles: unsettledDeletionMirrors,
                incompleteMarker: WorkspaceRecoveryService.defaultIncompleteRecoveryMarker,
                pendingCleanup: pendingWorktreeCleanup,
                excludingItemIdentities: unsettledDeletionMirrorIDs,
                excludedByIdentity: { movedDeletionMirrors = $0.map(\.path) },
                vouchedWithoutScan: { recoveryVouchedWithoutScan = true },
                registeredFolders: registryComplete ? mirrorRegistry.map { $0.folders() } ?? [] : nil,
                afterImport: {
                    // A mirror an older build wrote recreates plugin rows:
                    // fold them onto activations before anything runs.
                    PluginActivationMigration.migrateIfNeeded(modelContext: modelContext)
                    // Recovered activations meet the library's definitions:
                    // renames move, nothing is released (`PluginUpdateService`).
                    reconcilePluginActivations(modelContext: modelContext)
                    settleInterruptedWork(modelContext: modelContext, autoExportWorkspaces: true)
                },
                // A pending deletion, one made while recovery loads included,
                // keeps its mirror out by path or, wherever a copy of it is
                // now, as across volumes where its identity doesn't follow,
                // by ID.
                deletionMirrorsNow: {
                    deletionStore.pendingMirrorPaths().map { paths in
                        (paths, Set(deletionStore.pending().map(\.workspaceID.uuidString)))
                    }
                },
                // Settlement removes those wherever they are.
                excludedByWorkspaceID: { movedDeletionMirrors += $0.map(\.path) },
                loadedMirrors: { WorkspaceRecoveryTrust.recordLoadedMirrors($0.map(\.path)) }
            )
            workspaceRecoveryAfterLaunch = Task { @MainActor in
                // Only a recovery that loaded every mirror it found vouches
                // for the store's owners and pins; otherwise destructive
                // cleanup waits for a launch whose recovery does.
                guard await recovery.value else {
                    WorkspaceRecoveryTrust.set(.untrusted)
                    AppLogger.audit(.workspaceRecoveryFailed, category: "Persistence", fields: [
                        "operation": "recover_workspaces", "reason": "mirror_unloadable_cleanup_deferred"
                    ], level: .error)
                    return
                }
                workspaceRecoveryTrusted = true
                // Trusted without a scan, the store vouches for its pins, but
                // a workspace only a mirror holds could share a connector's
                // namespace: credential cleanups wait, and their records make
                // the next launch scan.
                WorkspaceRecoveryTrust.set(recoveryVouchedWithoutScan ? .vouchedWithoutScan : .trusted)
                // An interrupted Remove only needs the store's activations,
                // which a recovery that loaded every mirror vouches for; it
                // releases no credential, so it doesn't wait for a scan.
                PluginRemoveJournal.resumePending(modelContext: modelContext)
                // Only a scan vouches for credential owners: on a launch that
                // skipped it, even a cleanup recorded meanwhile waits. Each
                // pass spares what the other's pending records hold, so an
                // unconfirmed workspace deletion is dropped only after both.
                // Rewriting saved projections needs a trusted store, but
                // does not require the credential-ownership scan.
                PluginSourceOperationRecovery(library: CapabilityLibrary(), store: PluginSourceStore())
                    .resumePending(modelContext: modelContext)
                PluginOperationRecovery.resumePending(modelContext: modelContext)
                // Credential garbage collection is not execution recovery.
                // Keep its destructive ordering in one retained task, while
                // background mirror writes allow the scheduler and UI to run.
                credentialCleanupAfterLaunch = Task { @MainActor in
                    await WorkspacePersistenceWork.withCleanupJob {
                        guard !Task.isCancelled, WorkspaceRecoveryTrust.allowsCleanup else { return }
                        // A privacy prompt or a stalled volume waits here, off
                        // the main actor, instead of inside the passes below.
                        await StartupCleanupPathPreflight.run(StartupCleanupPathPreflight.paths(
                            modelContext: modelContext, movedMirrors: movedDeletionMirrors))
                        guard !Task.isCancelled, WorkspaceRecoveryTrust.allowsCleanup else { return }
                        do {
                            // As for the outbox pass below: decoded off the main
                            // actor first, and nothing at all when no deletion
                            // is pending, for which the pass reads nothing. The
                            // gate is asked again for this pass alone; the
                            // journals after it ask on their own, as before.
                            let deletionMirrors = await WorkspaceDeletionCleanupService.decodeMirrorsAhead(
                                modelContext: modelContext)
                            if !Task.isCancelled, WorkspaceRecoveryTrust.allowsCleanup {
                                MainThreadPhase.tracking("startup_cleanup_workspace_deletions") {
                                    WorkspaceDeletionCleanupService.resumePending(modelContext: modelContext,
                                        movedMirrors: movedDeletionMirrors, dropsUnconfirmed: false, decodedAhead: deletionMirrors)
                                }
                            }
                        }
                        await ConnectorCredentialGenerationJournal.resumeAfterWorkspaceRecoveryAsync(modelContext: modelContext)
                        await SkillCredentialGenerationJournal.resumeAfterWorkspaceRecoveryAsync(modelContext: modelContext)
                        do {
                            // The mirrors the outbox pass reads are decoded off the
                            // main actor first; the pass uses a decode only for the
                            // bytes it then reads itself. Scoped, so the decodes
                            // go as soon as the pass returns.
                            let decodedMirrors = await ConnectorCredentialCleanup.decodeMirrorsAhead(modelContext: modelContext)
                            guard !Task.isCancelled, WorkspaceRecoveryTrust.allowsCleanup else { return }
                            MainThreadPhase.tracking("startup_cleanup_connector_outbox") {
                                ConnectorCredentialCleanup.resumePending(modelContext: modelContext, decodedAhead: decodedMirrors)
                            }
                        }
                        guard !Task.isCancelled, WorkspaceRecoveryTrust.allowsCleanup else { return }
                        // A former built-in's leftover activation would stop every
                        // launch in its workspace at preflight. Its Remove rewrites
                        // workspace mirrors, which the preflight above has touched
                        // off the main actor; the outbox below cleans its secrets.
                        // It can wait a while for edits someone else has yet to
                        // save, so the gate is asked again on the way and after.
                        await RetiredBuiltInActivationCleanup.retireActivationsOnceSaved(
                            modelContext: modelContext,
                            mayRun: { !Task.isCancelled && WorkspaceRecoveryTrust.allowsCleanup })
                        guard !Task.isCancelled, WorkspaceRecoveryTrust.allowsCleanup else { return }
                        await PluginSecretCleanupOutbox.resumePendingAsync(modelContext: modelContext)
                        guard !Task.isCancelled, WorkspaceRecoveryTrust.allowsCleanup else { return }
                        MainThreadPhase.tracking("startup_cleanup_drop_unconfirmed") {
                            WorkspaceDeletionCleanupService.dropUnconfirmed(
                                modelContext: modelContext, rescanMarker: WorkspaceRecoveryService.defaultIncompleteRecoveryMarker)
                        }
                    }
                }
            }
        }
        // Recovery may have re-created plugin rows from a mirror an older build
        // wrote; fold them onto activations now rather than next launch.
        PluginActivationMigration.migrateIfNeeded(modelContext: modelContext)
        // The built-in sync in ContentView.handleAppear may have brought new
        // definitions; every activation is reconciled with what is installed.
        reconcilePluginActivations(modelContext: modelContext)
        runOneTimeSkillMigrationsIfNeeded(modelContext: modelContext)
        settleInterruptedWork(modelContext: modelContext, autoExportWorkspaces: !skipWorkspaceRecovery)
    }

    /// The automatic reconcile: renamed components move, and an activation
    /// records the new definition only when nothing would be released.
    @MainActor
    private static func reconcilePluginActivations(modelContext: ModelContext) {
        do {
            try PluginUpdateService.reconcileAll(modelContext: modelContext, mode: .automatic)
        } catch {
            AppLogger.audit(.capabilityEnableFailed, category: "Capabilities", fields: [
                "operation": "plugin_reconcile", "error_type": String(describing: error)
            ], level: .error)
        }
    }

    /// Settles the runs and turn requests a crash or quit left in flight.
    @MainActor
    private static func settleInterruptedWork(modelContext: ModelContext, autoExportWorkspaces: Bool) {
        runtimeSettlementAutoExportWorkspaces = autoExportWorkspaces
        RuntimeTurnSettlementRecoveryService.prepare(modelContext: modelContext, autoExport: autoExportWorkspaces)
        TaskRunLifecycleService.recoverOrphanedRunningRuns(
            modelContext: modelContext,
            autoExportWorkspaces: autoExportWorkspaces
        )
        TaskTurnRequestRecoveryService.recoverInterruptedRequests(
            modelContext: modelContext,
            autoExportWorkspaces: autoExportWorkspaces
        )
        LivePermissionApprovalRecovery.recover(modelContext: modelContext, autoExportWorkspaces: autoExportWorkspaces)
    }

    @MainActor private static var runtimeSettlementRecovery: Task<Void, Never>?
    @MainActor private static var runtimeSettlementAutoExportWorkspaces = true
    @MainActor private static var worktreeCleanupRecovery: Task<Void, Never>?

    /// Settles interrupted work and reconciles plugin activations with the
    /// library (`runDeferredStartupWork`). `ContentView` starts the task
    /// scheduler only after this, so an overdue schedule never launches
    /// against a definition its activation hasn't met yet.
    @MainActor
    static func recoverInterruptedWork(modelContext: ModelContext, taskQueue: TaskQueue) async {
        runDeferredStartupWork(modelContext: modelContext)
        await recoverTaskFolderSnapshots(modelContext: modelContext)
        await recoverPendingWorktreeCleanup(modelContext: modelContext, taskQueue: taskQueue)
        await recoverRuntimeSettlements(modelContext: modelContext, taskQueue: taskQueue)
        await sweepWorkspaceContainers(modelContext: modelContext)
    }

    /// Clears what earlier sessions left in Docker. Only once every task is
    /// loaded, since a task that is missing from the store loses its container.
    @MainActor
    private static func sweepWorkspaceContainers(modelContext: ModelContext) async {
        guard !ProcessInfo.processInfo.arguments.contains(where: { $0.hasPrefix("--uitesting") }) else { return }
        await workspaceRecoveryAfterLaunch?.value
        guard workspaceRecoveryAfterLaunch != nil, workspaceRecoveryTrusted else { return }
        TaskHostFolders.sweep { WorkspaceContainerCleanup.use(ofTask: $0, in: modelContext) }
        // Not awaited: Docker can be slow to answer and nothing waits for this.
        Task { @MainActor in
            await WorkspaceContainerCleanup().sweep { WorkspaceContainerCleanup.use(ofTask: $0, in: modelContext) }
            WorkspaceContainerPreparationRecovery.start(in: modelContext)
        }
    }

    @MainActor
    private static func recoverPendingWorktreeCleanup(modelContext: ModelContext, taskQueue: TaskQueue) async {
        guard !ProcessInfo.processInfo.arguments.contains(where: { $0.hasPrefix("--uitesting") }) else { return }
        // Pins that keep a worktree may live only in mirrors a skipped,
        // blocked, or partly failed recovery didn't import, so cleanup waits
        // for a launch whose recovery loaded every mirror, as workspace
        // deletion settlement does.
        await workspaceRecoveryAfterLaunch?.value
        guard workspaceRecoveryAfterLaunch != nil, workspaceRecoveryTrusted else {
            AppLogger.audit(.workspaceRecoveryFailed, category: "Persistence", fields: [
                "operation": "worktree_cleanup", "reason": "deferred_until_workspace_recovery"
            ], level: .warning)
            return
        }
        if let recovery = worktreeCleanupRecovery { await recovery.value; return }
        let recovery = Task { @MainActor in
            // Interrupted creations settle first, so a worktree whose binding
            // was never saved is removed rather than left unowned.
            _ = await TaskWorktreeCleanupService.resumeInterruptedCreations(modelContext: modelContext, resourceQueue: taskQueue)
            _ = await TaskWorktreeCleanupService.resumePending(modelContext: modelContext, resourceQueue: taskQueue)
        }
        worktreeCleanupRecovery = recovery
        await recovery.value
    }

    @MainActor
    static func recoverRuntimeSettlements(modelContext: ModelContext, taskQueue: TaskQueue) async {
        guard !ProcessInfo.processInfo.arguments.contains(where: { $0.hasPrefix("--uitesting") }) else { return }
        if let recovery = runtimeSettlementRecovery { await recovery.value; return }
        let recovery = Task { @MainActor in
            await RuntimeTurnSettlementRecoveryService.resume(modelContext: modelContext, taskQueue: taskQueue,
                autoExport: runtimeSettlementAutoExportWorkspaces)
        }
        runtimeSettlementRecovery = recovery
        await recovery.value
    }

    /// One recovery for the process: every window's startup awaits the same
    /// one, so none replays queued turns while another is still comparing.
    @MainActor private static var taskFolderSnapshotRecovery: Task<Void, Never>?
    /// Rebuilding workspaces from their mirrors, when the store has none; the
    /// tasks it imports may hold baselines to recover.
    @MainActor private static var credentialCleanupAfterLaunch: Task<Void, Never>?
    @MainActor private static var workspaceRecoveryAfterLaunch: Task<Void, Never>?
    /// Set once this launch's recovery loaded every mirror it found.
    @MainActor private static var workspaceRecoveryTrusted = false
    /// Pending deletions' mirrors recovery found away from their pinned
    /// paths, matched by identity, for settlement to remove.
    @MainActor private static var movedDeletionMirrors: [String] = []
    @MainActor private static var recoveryVouchedWithoutScan = false

    /// Compares every task-folder baseline a run left behind — interrupted by
    /// a crash, or cancelled by a quit before its worker compared — after
    /// `runDeferredStartupWork` has settled orphaned runs and before the queue
    /// replays recovered turns: a new run on the same task would otherwise
    /// change its folder mid-comparison, or replace its baseline.
    @MainActor
    public static func recoverTaskFolderSnapshots(modelContext: ModelContext) async {
        if let recovery = taskFolderSnapshotRecovery {
            await recovery.value
            return
        }
        let recovery = Task { @MainActor in
            await performTaskFolderSnapshotRecovery(modelContext: modelContext)
        }
        taskFolderSnapshotRecovery = recovery
        await recovery.value
    }

    @MainActor
    private static func performTaskFolderSnapshotRecovery(modelContext: ModelContext) async {
        let arguments = ProcessInfo.processInfo.arguments
        guard !arguments.contains(where: { $0.hasPrefix("--uitesting") }) else { return }
        let skipWorkspaceRecovery = arguments.contains("--skip-workspace-recovery") ||
            ["1", "true", "yes"].contains(
                ProcessInfo.processInfo.environment["ASTRA_SKIP_WORKSPACE_RECOVERY"]?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .lowercased()
            )
        await workspaceRecoveryAfterLaunch?.value
        await TaskFolderRunSnapshot.recoverPersistedBaselines(
            modelContext: modelContext,
            autoExportWorkspaces: !skipWorkspaceRecovery
        )
    }

    /// Guards `runDeferredStartupMigrations`. Separate from
    /// `hasRunDeferredStartupWork` because the two run at different points in
    /// the caller's sequence.
    @MainActor private static var hasRunDeferredStartupMigrations = false

    /// One-time performance migrations, kept out of `runDeferredStartupWork` so
    /// they run *after* crash recovery and turn replay rather than in front of
    /// them: a run left `.running` by a crash occupies the queue until
    /// `recoverOrphanedRunningRuns` reclaims it, so recovery must never queue
    /// behind a whole-store sweep.
    ///
    /// `async` because the sweep yields the main actor between batches; a
    /// legacy store with tens of thousands of runs would otherwise freeze the
    /// first launch after an update for the length of the pass.
    @MainActor
    public static func runDeferredStartupMigrations(modelContext: ModelContext) async {
        guard !hasRunDeferredStartupMigrations else { return }
        hasRunDeferredStartupMigrations = true

        let isUITesting = ProcessInfo.processInfo.arguments.contains(where: { $0.hasPrefix("--uitesting") })
        guard !isUITesting else { return }

        await TaskRunProtocolMarkerBackfillService.backfillIfNeeded(
            modelContext: modelContext,
            currentBuild: AppBuildInfo.current.build
        )
        // Clears credentials that pre-redaction builds wrote into transcripts.
        // Deferred like the rest: it is remediation of an already-persisted
        // leak, not a precondition for anything running now, and the funnel
        // stops new ones regardless of whether this pass has finished.
        await PersistedCredentialPurgeService.purgeIfNeeded(
            modelContext: modelContext,
            currentBuild: AppBuildInfo.current.build
        )
        // Rewrites Codex runs that stored the thread's running total as their own usage.
        // Deferred with the other repairs: it corrects history, and new runs record
        // their own share regardless.
        await CodexSessionUsageCorrectionService.correctIfNeeded(
            modelContext: modelContext,
            currentBuild: AppBuildInfo.current.build
        )
    }

    /// Legacy Skill data backfills, gated on the build number so they run once
    /// per app update instead of fetching the whole Skill table three times on
    /// every launch. The two migrations share a single fetch and a single save.
    @MainActor
    private static func runOneTimeSkillMigrationsIfNeeded(modelContext: ModelContext) {
        let currentBuild = AppBuildInfo.current.build
        if UserDefaults.standard.string(forKey: AppStorageKeys.completedStartupSkillMigrationsBuild) == currentBuild {
            return
        }

        let skills: [Skill]
        do {
            skills = try modelContext.fetch(FetchDescriptor<Skill>())
        } catch {
            AppLogger.audit(.skillToolPermissionChanged, category: "App", fields: [
                "migration": "startup_skill_migrations",
                "stage": "fetch_failed",
                "error_type": String(describing: type(of: error))
            ], level: .error)
            return
        }

        let disallowedMigrated = migrateDisallowedToolsToBehavior(in: skills)
        let globalMarked = markBuiltInSkillsAsGlobal(in: skills)

        if disallowedMigrated > 0 || globalMarked > 0 {
            do {
                // Skills are global (not workspace-scoped), so there is no
                // workspace JSON mirror to refresh. The throwing coordinator
                // path (not synchronicity — every variant here is synchronous)
                // is what lets the catch below skip setting the build flag on
                // a failed save, so the migration retries next launch.
                try WorkspacePersistenceCoordinator.saveAndAutoExportOrThrow(
                    workspace: nil,
                    modelContext: modelContext
                )
            } catch {
                AppLogger.audit(.skillToolPermissionChanged, category: "App", fields: [
                    "migration": "startup_skill_migrations",
                    "stage": "save_failed",
                    "error_type": String(describing: type(of: error))
                ], level: .error)
                // Leave the build flag unset so the migration retries next launch.
                return
            }
        }
        UserDefaults.standard.set(currentBuild, forKey: AppStorageKeys.completedStartupSkillMigrationsBuild)
    }

    /// One-time migration: move disallowedTools into behaviorInstructions, then clear the array.
    /// Mutates `skills` in place; the caller owns the fetch and the save. Returns the count changed.
    @discardableResult
    private static func migrateDisallowedToolsToBehavior(in skills: [Skill]) -> Int {
        var migrated = 0
        for skill in skills where !skill.disallowedTools.isEmpty {
            let toolList = skill.disallowedTools.joined(separator: ", ")
            let rule = "\nDo NOT use these tools: \(toolList)."
            if !skill.behaviorInstructions.contains(rule) {
                skill.behaviorInstructions += rule
            }
            skill.disallowedTools = []
            migrated += 1
        }
        if migrated > 0 {
            AppLogger.audit(.skillToolPermissionChanged, category: "App", fields: [
                "migration": "disallowed_tools_to_behavior",
                "skill_count": String(migrated)
            ])
        }
        return migrated
    }

    /// Mark universal skills as global so they're hidden from workspace skill lists.
    /// Mutates `skills` in place; the caller owns the fetch and the save. Returns the count changed.
    @discardableResult
    private static func markBuiltInSkillsAsGlobal(in skills: [Skill]) -> Int {
        var updated = 0
        for skill in skills where Skill.isBuiltInName(skill.name) && !skill.isBuiltIn {
            skill.isGlobal = true
            skill.isBuiltIn = true
            updated += 1
        }
        if updated > 0 {
            AppLogger.audit(.skillToolPermissionChanged, category: "App", fields: [
                "migration": "builtin_skills_global",
                "skill_count": String(updated)
            ])
        }
        return updated
    }

    @AppStorage(AppearancePreference.storageKey) private var appearanceRaw = AppearancePreference.system.rawValue

    private var resolvedAppearance: AppearancePreference {
        AppearancePreference(rawValue: appearanceRaw) ?? .system
    }

    public var body: some Scene {
        WindowGroup(AppChannel.current.displayName, id: AppWindowIDs.main) {
            switch ApplicationLaunchRoot.resolve(
                isInstallerOnlyLaunch: ApplicationInstallationCoordinator.isInstallerOnlyLaunch,
                hasStartupBlocker: startupBlocker != nil
            ) {
            case .installerPlaceholder:
                // Never construct ContentView during a disk-image installer
                // launch: its appearance work loads catalogs and repairs
                // application state. The app delegate owns the only active UI.
                ApplicationInstallerLaunchPlaceholder()
            case .startupBlocked:
                if let startupBlocker {
                    StoreStartupBlockedView(
                        blocker: startupBlocker,
                        appUpdateController: appUpdateController
                    )
                }
            case .main:
                // ContentView's startup work reads the workspace folders on
                // the main actor, so it is built only once they have answered
                // (`StartupFolderAccessGate`). A link that opens the app is
                // kept for it meanwhile.
                StartupFolderAccessRoot(gate: folderAccess, folders: {
                    StartupFolderAccessGate.workspaceFolders(in: modelContainer.mainContext)
                }) {
                    ContentView(
                        appUpdateController: appUpdateController,
                        runtime: runtime
                    )
                        .environmentObject(appSettings)
                        .environmentObject(feedbackRouter)
                        .environmentObject(feedbackCrashOfferService)
                        .onAppear {
                            appDelegate.runtimeController = runtime
                            // Gives the delegate the main context it needs to drain
                            // debounced workspace mirror exports on quit.
                            appDelegate.modelContainer = modelContainer
                        }
                        // On the main view, not around the folder gate: the gate
                        // shows a placeholder first, and swapping it for this view
                        // dismissed an alert presented from outside before it showed.
                        .alert(
                            PersistentStoreRecoveryNotice.title,
                            isPresented: Binding(
                                get: { storeRecoveryNotice != nil },
                                set: { if !$0 { storeRecoveryNotice = nil } }
                            ),
                            presenting: storeRecoveryNotice
                        ) { notice in
                            // Only these clear the kept notice: the alert is also
                            // dismissed when the app quits with it open.
                            Button("Show Previous Store") {
                                PendingStoreRecoveryNotice.clear()
                                NSWorkspace.shared.activateFileViewerSelecting([
                                    URL(fileURLWithPath: notice.previousStorePath)
                                ])
                            }
                            Button("OK", role: .cancel) { PendingStoreRecoveryNotice.clear() }
                        } message: { notice in
                            Text(notice.message)
                        }
                }
                    .frame(minWidth: AppWindowLayout.mainMinimumWidth, minHeight: AppWindowLayout.mainMinimumHeight)
                    .tint(Stanford.interactive)
                    .preferredColorScheme(resolvedAppearance.colorScheme)
                    .onOpenURL { url in
                        guard let route = AstraExternalRouteCodec.route(from: url) else { return }
                        AstraExternalRouteStore.shared.submit(route)
                    }
            }
        }
        .modelContainer(modelContainer)
        .defaultSize(width: AppWindowLayout.mainDefaultWidth, height: AppWindowLayout.mainDefaultHeight)
        .commands {
            // Replace SwiftUI's synthesized NewItemCommands. Besides giving
            // ASTRA deterministic ownership of this menu, this avoids a
            // macOS 26.5 restored-window recursion in scene command discovery.
            // The first item preserves the standard Command-N behavior. Manual
            // re-entry for the first-run wizard remains available; the normal path is
            // automatic (auto-shown once on first launch, then
            // `hasCompletedOnboarding` flips true). This item re-opens
            // the wizard on demand without touching any other app state.
            CommandGroup(replacing: .newItem) {
                NewMainWindowMenuItem()
                Divider()
                // Workspace creation via the File menu. The sidebar's
                // + button in the WORKSPACES header calls the same
                // closure. Import used to live next to New in a Menu
                // inside the sidebar header; it graduated here so the
                // sidebar + button could be a single direct action.
                NewWorkspaceMenuItem()
                ImportWorkspaceMenuItem()
                Divider()
                Button("Show Onboarding Wizard…") {
                    OnboardingReplayRequestService.request()
                }
            }

            CommandGroup(replacing: .appInfo) {
                AboutAstraMenuItem()
            }

            CommandGroup(after: .help) {
                ReportProblemMenuItem()
            }

            CommandGroup(after: .toolbar) {
                Button("Increase Size") {
                    Stanford.uiScale = min(Stanford.uiScale + 0.1, 1.5)
                }
                .keyboardShortcut("+", modifiers: .command)

                Button("Decrease Size") {
                    Stanford.uiScale = max(Stanford.uiScale - 0.1, 0.7)
                }
                .keyboardShortcut("-", modifiers: .command)

                Button("Reset Size") {
                    Stanford.uiScale = 1.0
                }
                .keyboardShortcut("0", modifiers: .command)
            }
        }

        Window("About \(AppChannel.current.displayName)", id: aboutAstraWindowID) {
            AboutAstraView()
                .tint(Stanford.interactive)
                .preferredColorScheme(resolvedAppearance.colorScheme)
        }
        .defaultSize(width: 620, height: 560)
        .windowResizability(.contentSize)

        Window("Logs", id: AppWindowIDs.logs) {
            LogViewerView()
                .frame(minWidth: 760, minHeight: 460)
                .tint(Stanford.interactive)
                .preferredColorScheme(resolvedAppearance.colorScheme)
                .environmentObject(feedbackRouter)
                .environmentObject(feedbackCrashOfferService)
                .modelContainer(modelContainer)
        }
        .defaultSize(width: 980, height: 620)
        .keyboardShortcut("l", modifiers: [.command, .option])

        Window("Usage", id: AppWindowIDs.usage) {
            UsageDashboardView()
                .frame(minWidth: 600, minHeight: 500)
                .tint(Stanford.interactive)
                .preferredColorScheme(resolvedAppearance.colorScheme)
                .modelContainer(modelContainer)
        }
        .defaultSize(width: 760, height: 620)
        .keyboardShortcut("u", modifiers: [.command, .option])

        Settings {
            SettingsView(appUpdateController: appUpdateController)
                .modelContainer(modelContainer)
                .preferredColorScheme(resolvedAppearance.colorScheme)
        }
    }
}
