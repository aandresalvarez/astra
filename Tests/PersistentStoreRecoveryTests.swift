import CoreData
import Foundation
import AppKit
import Testing
import UniformTypeIdentifiers
import ASTRACore
import ASTRAModels
import ASTRAPersistence
@testable import ASTRA

@Suite("Persistent Store Recovery")
struct PersistentStoreRecoveryTests {
    @Test("newer sidecar schema blocks without modifying store or metadata")
    func newerSidecarFailsClosedByteForByte() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let storeURL = root.appendingPathComponent("default.store")
        let storeBytes = Data("healthy-newer-store".utf8)
        try storeBytes.write(to: storeURL)
        let metadata = PersistentStoreCompatibilityMetadata(
            schemaVersion: 12,
            minimumReaderSchemaVersion: 12,
            channel: "dev",
            appVersion: "0.2.0",
            appBuild: "20",
            gitCommit: "newer",
            bundlePath: "/tmp/ASTRA Dev.app"
        )
        try PersistentStoreCompatibilityService.writeMetadata(metadata, for: storeURL)
        let metadataURL = PersistentStoreCompatibilityService.metadataURL(for: storeURL)
        let metadataBytes = try Data(contentsOf: metadataURL)

        #expect(PersistentStoreCompatibilityService.assess(
            storeURL: storeURL,
            latestSupportedSchemaVersion: 11
        ) == .requiresNewerReader(requiredSchemaVersion: 12))
        #expect(try Data(contentsOf: storeURL) == storeBytes)
        #expect(try Data(contentsOf: metadataURL) == metadataBytes)
    }

    @Test("matching sidecar schema is compatible")
    func matchingSidecarIsCompatible() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let storeURL = root.appendingPathComponent("default.store")
        try Data().write(to: storeURL)
        try PersistentStoreCompatibilityService.writeMetadata(
            PersistentStoreCompatibilityMetadata(
                schemaVersion: 12,
                minimumReaderSchemaVersion: 12,
                channel: "dev",
                appVersion: "0.2.0",
                appBuild: "20",
                gitCommit: "same",
                bundlePath: "/tmp/ASTRA Dev.app"
            ),
            for: storeURL
        )

        #expect(PersistentStoreCompatibilityService.assess(
            storeURL: storeURL,
            latestSupportedSchemaVersion: 12
        ) == .compatible(storeSchemaVersion: 12))
    }

    @Test("legacy Core Data metadata identifies a newer schema read only")
    func legacyMetadataIdentifiesNewerSchema() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let storeURL = root.appendingPathComponent("legacy.store")
        try Data("unchanged".utf8).write(to: storeURL)
        let before = try Data(contentsOf: storeURL)

        let result = PersistentStoreCompatibilityService.assess(
            storeURL: storeURL,
            latestSupportedSchemaVersion: 11,
            persistentStoreMetadata: [NSStoreModelVersionIdentifiersKey: ["12.0.0"]]
        )

        #expect(result == .requiresNewerReader(requiredSchemaVersion: 12))
        #expect(try Data(contentsOf: storeURL) == before)
    }

    @Test("unrecognized legacy metadata remains unknown")
    func unrecognizedLegacyMetadataFailsClosed() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let storeURL = root.appendingPathComponent("legacy.store")
        try Data().write(to: storeURL)

        #expect(PersistentStoreCompatibilityService.assess(
            storeURL: storeURL,
            latestSupportedSchemaVersion: 11,
            persistentStoreMetadata: [:]
        ) == .unknown)
    }

    @Test("orphaned compatibility sidecar is ignored when its store is missing")
    func orphanedSidecarIsIgnored() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let storeURL = root.appendingPathComponent("missing.store")
        try PersistentStoreCompatibilityService.writeMetadata(
            PersistentStoreCompatibilityMetadata(
                schemaVersion: 15,
                minimumReaderSchemaVersion: 15,
                channel: "dev",
                appVersion: "0.3.0",
                appBuild: "30",
                gitCommit: "orphan",
                bundlePath: "/tmp/ASTRA Dev.app"
            ),
            for: storeURL
        )

        #expect(PersistentStoreCompatibilityService.assess(
            storeURL: storeURL,
            latestSupportedSchemaVersion: 12
        ) == .unknown)
    }

    @Test("development incompatibility prefers a registered compatible build")
    func developmentPolicyPrefersCompatibleBuild() {
        let blocker = PersistentStoreRecoveryPolicy.incompatibleBlocker(
            requiredSchemaVersion: 12,
            supportedSchemaVersion: 11,
            channel: "dev",
            compatibleBundlePath: "/tmp/ASTRA Dev V12.app"
        )

        #expect(blocker.kind == .incompatible(required: 12, supported: 11))
        #expect(blocker.actions.first == .openCompatibleBuild(bundlePath: "/tmp/ASTRA Dev V12.app"))
        #expect(blocker.actions.contains(.chooseStore))
        #expect(blocker.actions.contains(.quit))
    }

    @Test("production incompatibility routes through the updater")
    func productionPolicyUsesUpdater() {
        let blocker = PersistentStoreRecoveryPolicy.incompatibleBlocker(
            requiredSchemaVersion: 12,
            supportedSchemaVersion: 11,
            channel: "prod",
            compatibleBundlePath: nil
        )
        #expect(blocker.actions.first == .checkForUpdates)
    }

    @Test("development incompatibility can locate a pre-registry build")
    func developmentPolicyCanLocateCompatibleBuild() {
        let blocker = PersistentStoreRecoveryPolicy.incompatibleBlocker(
            requiredSchemaVersion: 12,
            supportedSchemaVersion: 11,
            channel: "dev",
            compatibleBundlePath: nil
        )
        #expect(blocker.actions.first == .locateCompatibleBuild(requiredSchemaVersion: 12))
    }

    @Test("unknown open failures offer an update where there is an updater, then a new store")
    func unknownOpenFailureOffersWayForward() {
        let development = PersistentStoreRecoveryPolicy.unknownOpenFailureBlocker(channel: "dev")
        let production = PersistentStoreRecoveryPolicy.unknownOpenFailureBlocker(
            channel: "prod",
            diagnostics: ["error_domains": "NSCocoaErrorDomain,NSSQLiteErrorDomain", "error_codes": "134110,14"]
        )

        #expect(development.actions == [.startFreshStore, .retry, .chooseStore, .revealStore, .quit])
        #expect(production.actions == [.checkForUpdates, .startFreshStore, .retry, .chooseStore, .revealStore, .quit])
        #expect(production.technicalDetail
            == "reason=store_open_failed error_codes=134110,14 error_domains=NSCocoaErrorDomain,NSSQLiteErrorDomain")
    }

    @Test("every blocker offers more than showing the store or quitting")
    func everyBlockerOffersWayForward() {
        for channel in ["prod", "beta", "dev"] {
            let blockers = Self.allBlockers(channel: channel)
            for blocker in blockers {
                // A development binary linked for another channel is a build
                // error that only a rebuild fixes.
                let isDevelopmentBuildError = channel == "dev" && blocker.title == "ASTRA build channel mismatch"
                #expect(blocker.offersWayForward || isDevelopmentBuildError, "\(channel) \(blocker.title) has no way forward")
                #expect(blocker.actions.suffix(2) == [.revealStore, .quit], "\(channel) \(blocker.title)")
                #expect(blocker.technicalDetail.hasPrefix("reason="), "\(channel) \(blocker.title)")
                // Details are shown on screen and copied into reports: no paths.
                #expect(!blocker.technicalDetail.contains("/"), "\(channel) \(blocker.title)")
                #expect(blocker.actions.contains(.checkForUpdates) == (channel != "dev")
                    || blocker.kind == .leaseConflict || blocker.kind == .contention,
                    "\(channel) \(blocker.title)")
            }
        }
    }

    @Test("a new store is offered only to the process holding the store lease")
    func freshStoreRequiresTheStoreLease() {
        let held = PersistentStoreRecoveryPolicy.unknownOpenFailureBlocker(channel: "prod", holdsStoreLease: true)
        let notHeld = PersistentStoreRecoveryPolicy.unknownOpenFailureBlocker(channel: "prod", holdsStoreLease: false)
        #expect(held.actions.contains(.startFreshStore))
        #expect(!notHeld.actions.contains(.startFreshStore))

        for blocker in [
            PersistentStoreRecoveryPolicy.leaseHeldBlocker(ownerDescription: "Another copy owns it."),
            PersistentStoreRecoveryPolicy.leaseFailedBlocker(channel: "prod", errorType: "POSIXError"),
            PersistentStoreRecoveryPolicy.storeDirectoryBlocker(channel: "prod", errorType: "CocoaError"),
            PersistentStoreRecoveryPolicy.contentionBlocker()
        ] {
            #expect(!blocker.actions.contains(.startFreshStore), "\(blocker.title)")
            #expect(blocker.actions.first == .retry, "\(blocker.title)")
        }
    }

    @Test("production incompatibility offers an update first, then a new store beside the newer one")
    func productionIncompatibilityOffersUpdateThenNewStore() {
        let blocker = PersistentStoreRecoveryPolicy.incompatibleBlocker(
            requiredSchemaVersion: 23,
            supportedSchemaVersion: 22,
            channel: "prod",
            compatibleBundlePath: nil
        )
        #expect(blocker.actions == [.checkForUpdates, .startFreshStore, .chooseStore, .revealStore, .quit])
        #expect(blocker.technicalDetail == "reason=store_requires_newer_build required_schema=23 supported_schema=22")
    }

    @Test("the screen shows the first action as primary and a forward second action beside it")
    func actionLayoutPromotesForwardSecondAction() {
        let forward = PersistentStoreRecoveryActionLayout(
            actions: [.checkForUpdates, .startFreshStore, .retry, .revealStore, .quit]
        )
        #expect(forward.primary == .checkForUpdates)
        #expect(forward.secondary == .startFreshStore)
        #expect(forward.menu == [.retry, .revealStore, .quit])

        let retryOnly = PersistentStoreRecoveryActionLayout(actions: [.retry, .revealStore, .quit])
        #expect(retryOnly.primary == .retry)
        #expect(retryOnly.secondary == nil)
        #expect(retryOnly.menu == [.revealStore, .quit])
    }

    @Test("copied details name the build, channel, schema and macOS before the blocker detail")
    func diagnosticReportNamesTheBuild() {
        let report = PersistentStoreRecoveryPolicy.diagnosticReport(
            blocker: PersistentStoreRecoveryPolicy.contentionBlocker(),
            version: "0.1.36",
            build: "10036",
            channel: "prod",
            schemaVersion: 22,
            osVersion: "26.7.3"
        )
        #expect(report == "ASTRA 0.1.36 (10036) channel=prod schema=V22 macOS 26.7.3\nreason=store_busy retry_count=3")
    }

    @MainActor
    @Test("a new store is validated before it is atomically activated, in production too")
    func freshStoreRecoveryValidatesBeforeActivation() throws {
        let target = URL(fileURLWithPath: "/tmp/astra-fresh-store-test.store")
        for (build, channel) in [("dev", AppChannel.development), ("prod", .production), ("beta", .beta)] {
            var operations: [String] = []
            let result = try FreshStoreRecoveryService.createAndActivateFreshStore(
                buildChannel: build,
                effectiveChannel: channel,
                makeRecoveryURL: {
                    operations.append("allocate")
                    return target
                },
                createContainer: { url in
                    #expect(url == target)
                    operations.append("create")
                },
                validateIntegrity: { url in
                    #expect(url == target)
                    operations.append("validate")
                    return true
                },
                activateStore: { url in
                    #expect(url == target)
                    operations.append("activate")
                }
            )
            #expect(result == target)
            #expect(operations == ["allocate", "create", "validate", "activate"], "\(build)")
        }
    }

    @MainActor
    @Test("a new store that fails validation leaves the current store active")
    func freshStoreRecoveryDoesNotActivateInvalidStore() {
        let target = URL(fileURLWithPath: "/tmp/astra-invalid-fresh-store-test.store")
        var operations: [String] = []

        #expect(throws: FreshStoreRecoveryService.RecoveryError.integrityValidationFailed) {
            _ = try FreshStoreRecoveryService.createAndActivateFreshStore(
                buildChannel: "prod",
                effectiveChannel: .production,
                makeRecoveryURL: {
                    operations.append("allocate")
                    return target
                },
                createContainer: { _ in operations.append("create") },
                validateIntegrity: { _ in
                    operations.append("validate")
                    return false
                },
                activateStore: { _ in operations.append("activate") }
            )
        }

        #expect(operations == ["allocate", "create", "validate"])
    }

    @MainActor
    @Test("a binary linked for another channel never starts a new store")
    func freshStoreRecoveryRejectsChannelMismatchBeforeSideEffects() {
        var didAllocate = false
        var didActivate = false

        #expect(throws: FreshStoreRecoveryService.RecoveryError.channelMismatch) {
            _ = try FreshStoreRecoveryService.createAndActivateFreshStore(
                buildChannel: "dev",
                effectiveChannel: .production,
                makeRecoveryURL: {
                    didAllocate = true
                    return URL(fileURLWithPath: "/tmp/should-not-exist.store")
                },
                createContainer: { _ in },
                validateIntegrity: { _ in true },
                activateStore: { _ in didActivate = true }
            )
        }
        #expect(!didAllocate)
        #expect(!didActivate)
    }

    @Test("ASTRA starts a new store by itself at most once an hour")
    func automaticNewStoreIsRateLimited() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        #expect(PersistentStoreAutomaticNewStorePolicy.allows(lastAutomaticNewStore: nil, now: now))
        #expect(!PersistentStoreAutomaticNewStorePolicy.allows(
            lastAutomaticNewStore: now.addingTimeInterval(-10 * 60), now: now))
        #expect(PersistentStoreAutomaticNewStorePolicy.allows(
            lastAutomaticNewStore: now.addingTimeInterval(-61 * 60), now: now))
        // A record dated in the future counts as recent, never as permission.
        #expect(!PersistentStoreAutomaticNewStorePolicy.allows(
            lastAutomaticNewStore: now.addingTimeInterval(60), now: now))
    }

    @Test("the automatic new-store record survives a round trip and an unreadable one counts as none")
    func automaticNewStoreRecordRoundTrips() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("g2/automatic-store-recovery.json")
        #expect(AutomaticStoreRecoveryRecord.last(at: url) == nil)

        let entry = AutomaticStoreRecoveryRecord.Entry(
            recordedAt: Date(timeIntervalSince1970: 1_800_000_000),
            previousStorePath: "/tmp/old/default.store",
            reason: "store_open_failed"
        )
        #expect(AutomaticStoreRecoveryRecord.record(entry, at: url))
        #expect(AutomaticStoreRecoveryRecord.last(at: url) == entry)

        try Data("not json".utf8).write(to: url)
        #expect(AutomaticStoreRecoveryRecord.last(at: url) == nil)
    }

    @Test("the new-store notice is kept until it is dismissed and an unreadable one counts as none")
    func newStoreNoticeIsKeptUntilDismissed() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("g2/store-recovery-notice.json")
        #expect(PendingStoreRecoveryNotice.load(at: url) == nil)

        let notice = PersistentStoreRecoveryNotice(previousStorePath: "/tmp/old/default.store", reason: "store_open_failed")
        #expect(PendingStoreRecoveryNotice.save(notice, at: url))
        #expect(PendingStoreRecoveryNotice.load(at: url) == notice)
        PendingStoreRecoveryNotice.clear(at: url)
        #expect(PendingStoreRecoveryNotice.load(at: url) == nil)

        try Data("not json".utf8).write(to: url)
        #expect(PendingStoreRecoveryNotice.load(at: url) == nil)
    }

    @Test("only a broken active-store pointer starts a new store; a failed legacy migration stays blocked")
    func onlyABrokenPointerStartsANewStore() {
        typealias Failure = WorkspaceRecoveryService.PersistentStorePreparationError
        #expect(PersistentStoreAutomaticNewStorePolicy.startsNewStore(afterPreparationFailure: Failure.invalidActiveStorePointer))
        for failure: Error in [Failure.migrationFailed("snapshot"), Failure.migrationSourceMissing,
                               Failure.migrationDestinationExists, CocoaError(.fileReadNoPermission)] {
            #expect(!PersistentStoreAutomaticNewStorePolicy.startsNewStore(afterPreparationFailure: failure))
        }
    }

    @Test("only an unknown open failure starts a new store, never during a legacy-store migration")
    func onlyAnUnknownOpenFailureStartsANewStore() {
        let decisions: [PersistentStoreOpenDecision] = [.incompatibleNewerSchema, .transientContention, .verifiedCorruption, .blockedUnknown]
        for decision in decisions {
            #expect(PersistentStoreAutomaticNewStorePolicy.startsNewStore(afterOpenFailure: decision, legacyMigrationPending: false)
                == (decision == .blockedUnknown))
            #expect(!PersistentStoreAutomaticNewStorePolicy.startsNewStore(afterOpenFailure: decision, legacyMigrationPending: true))
        }
    }

    @Test("a pending plugin change keeps the screen from offering a new or another store")
    func pendingPluginChangesHideStoreSwitching() {
        let switching: [PersistentStoreRecoveryAction] = [.startFreshStore, .chooseStore]
        let closing: [PersistentStoreRecoveryAction] = [.revealStore, .quit]
        for channel in ["dev", "beta", "prod"] {
            let blockers: [PersistentStoreRecoveryBlocker] = Self.allBlockers(channel: channel)
            for blocker in blockers {
                let actions: [PersistentStoreRecoveryAction] = blocker.actions
                let unchanged = PersistentStoreRecoveryPolicy.availableActions(actions, pluginChangesPending: false)
                #expect(unchanged == actions)
                let available = PersistentStoreRecoveryPolicy.availableActions(actions, pluginChangesPending: true)
                let kept: [PersistentStoreRecoveryAction] = actions.filter { !switching.contains($0) }
                #expect(available == kept)
                let tail: [PersistentStoreRecoveryAction] = Array(available.suffix(2))
                #expect(tail == closing)
            }
        }
    }

    @Test("an interrupted plugin or source change bound to the old store holds back an automatic new store")
    func pendingPluginJournalsHoldBackANewStore() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = CapabilityLibrary(directory: root.appendingPathComponent("Capabilities"), publishesChanges: false)
        let approvals = CapabilityApprovalStore(directory: root.appendingPathComponent("Approvals"), publishesChanges: false)
        let sources = PluginSourceStore(root: root.appendingPathComponent("PluginSources"))
        func pending() -> Bool { PluginOperationJournals.hasPending(library: library, approvals: approvals, sources: sources) }
        #expect(!pending())

        let fileOperations = root.appendingPathComponent("CapabilitiesOperations")
        try FileManager.default.createDirectory(at: fileOperations, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: fileOperations.appendingPathComponent("notes.txt"))
        #expect(!pending())
        let fileJournal = fileOperations.appendingPathComponent(UUID().uuidString + ".json")
        try Data("{}".utf8).write(to: fileJournal)
        #expect(pending())
        try FileManager.default.removeItem(at: fileJournal)

        let intents = root.appendingPathComponent("PluginSources/OperationIntents")
        try FileManager.default.createDirectory(at: intents, withIntermediateDirectories: true)
        #expect(!pending())
        try Data("{}".utf8).write(to: intents.appendingPathComponent(UUID().uuidString + ".json"))
        #expect(pending())
    }

    @Test("a journal folder behind a parent that can't be searched counts as pending")
    func unsearchableJournalFolderCountsAsPending() throws {
        let root = try temporaryDirectory()
        let sourcesRoot = root.appendingPathComponent("PluginSources")
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: sourcesRoot.path)
            try? FileManager.default.removeItem(at: root)
        }
        let intents = sourcesRoot.appendingPathComponent("OperationIntents")
        try FileManager.default.createDirectory(at: intents, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: intents.appendingPathComponent(UUID().uuidString + ".json"))
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: sourcesRoot.path)

        #expect(!FileManager.default.fileExists(atPath: intents.path))
        #expect(PluginOperationJournals.holdsJournal(intents))
        #expect(!PluginOperationJournals.holdsJournal(root.appendingPathComponent("Missing/OperationIntents")))
    }

    @Test("a held store waits for the other copy and an update-first screen looks for the update by itself")
    func blockersNameTheirAutomaticRecovery() {
        #expect(PersistentStoreRecoveryPolicy.leaseHeldBlocker(ownerDescription: "Another copy owns it.")
            .automaticRecovery == .waitForStoreLease)
        #expect(PersistentStoreRecoveryPolicy.incompatibleBlocker(
            requiredSchemaVersion: 23, supportedSchemaVersion: 22, channel: "prod", compatibleBundlePath: nil
        ).automaticRecovery == .checkForUpdates)
        #expect(PersistentStoreRecoveryPolicy.incompatibleBlocker(
            requiredSchemaVersion: 23, supportedSchemaVersion: 22, channel: "dev", compatibleBundlePath: nil
        ).automaticRecovery == nil)
        #expect(PersistentStoreRecoveryPolicy.contentionBlocker().automaticRecovery == nil)
    }

    private static func allBlockers(channel: String) -> [PersistentStoreRecoveryBlocker] {
        [
            PersistentStoreRecoveryPolicy.channelMismatchBlocker(channel: channel),
            PersistentStoreRecoveryPolicy.storeDirectoryBlocker(channel: channel, errorType: "CocoaError"),
            PersistentStoreRecoveryPolicy.leaseHeldBlocker(ownerDescription: "Another copy owns it."),
            PersistentStoreRecoveryPolicy.leaseFailedBlocker(channel: channel, errorType: "POSIXError"),
            PersistentStoreRecoveryPolicy.storePreparationBlocker(channel: channel, errorType: "CocoaError", holdsStoreLease: true),
            PersistentStoreRecoveryPolicy.orphanedV12Blocker(channel: channel, holdsStoreLease: true),
            PersistentStoreRecoveryPolicy.contentionBlocker(),
            PersistentStoreRecoveryPolicy.unknownOpenFailureBlocker(channel: channel),
            PersistentStoreRecoveryPolicy.recoveryFailedBlocker(channel: channel, errorType: "CocoaError"),
            PersistentStoreRecoveryPolicy.pluginRecoveryBlocker(
                message: "m", technicalDetail: PersistentStoreRecoveryPolicy.detail(reason: "plugin_operations_pending"),
                channel: channel),
            PersistentStoreRecoveryPolicy.incompatibleBlocker(
                requiredSchemaVersion: 23, supportedSchemaVersion: 22, channel: channel, compatibleBundlePath: nil)
        ]
    }

    @Test("post-open fallback preserves the actual required schema")
    func postOpenFallbackPreservesRequiredSchema() {
        #expect(PersistentStoreRecoveryPolicy.requiredSchemaVersion(
            afterOpenFailure: .requiresNewerReader(requiredSchemaVersion: 15),
            supportedSchemaVersion: 11
        ) == 15)
        #expect(PersistentStoreRecoveryPolicy.requiredSchemaVersion(
            afterOpenFailure: .unknown,
            supportedSchemaVersion: 11
        ) == 12)
    }

    @Test("store selection failure preserves actionable compatibility detail")
    func storeSelectionFailurePreservesCompatibilityDetail() {
        let newerMessage = PersistentStoreRecoveryPolicy.storeSelectionFailureMessage(
            assessment: .requiresNewerReader(requiredSchemaVersion: 15),
            supportedSchemaVersion: 11
        )
        #expect(newerMessage?.contains("requires schema V15") == true)
        #expect(newerMessage?.contains("supports through V11") == true)
        #expect(PersistentStoreRecoveryPolicy.storeSelectionFailureMessage(
            assessment: .compatible(storeSchemaVersion: 11),
            supportedSchemaVersion: 11
        ) == nil)
    }

    @Test("store selection rejects compatibility metadata from another channel")
    func storeSelectionRejectsAnotherChannel() {
        let metadata = PersistentStoreCompatibilityMetadata(
            schemaVersion: 12,
            minimumReaderSchemaVersion: 12,
            channel: "prod",
            appVersion: "0.2.0",
            appBuild: "20",
            gitCommit: "prod",
            bundlePath: "/Applications/ASTRA.app"
        )
        let message = PersistentStoreRecoveryPolicy.storeSelectionChannelFailureMessage(
            metadata: metadata,
            currentChannel: "dev"
        )

        #expect(message?.contains("prod channel") == true)
        #expect(message?.contains("dev channel") == true)
        #expect(PersistentStoreRecoveryPolicy.storeSelectionChannelFailureMessage(
            metadata: metadata,
            currentChannel: "prod"
        ) == nil)
    }

    @MainActor
    @Test("compatible build picker permits selecting app bundles")
    func compatibleBuildPickerPermitsApplicationBundles() {
        let panel = NSOpenPanel()
        StoreStartupBlockedView.configureCompatibleBuildPanel(panel, requiredSchemaVersion: 15)

        #expect(panel.canChooseFiles)
        #expect(!panel.canChooseDirectories)
        #expect(!panel.allowsMultipleSelection)
        #expect(panel.allowedContentTypes == [.applicationBundle])
        #expect(panel.message?.contains("schema V15") == true)
    }

    @MainActor
    @Test("startup blocker keeps its compact frame out of workspace restoration")
    func startupBlockerPreservesWorkspaceFrameForRestoration() {
        let workspaceFrame = NSRect(x: 80, y: 60, width: 1_360, height: 900)
        let workspaceMinimumSize = NSSize(width: 900, height: 600)
        let window = NSWindow(
            contentRect: workspaceFrame,
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.contentMinSize = workspaceMinimumSize
        window.isRestorable = true
        let originalFrame = window.frame
        let coordinator = StoreStartupBlockedWindowConfigurator.Coordinator()

        coordinator.configure(window)

        #expect(window.contentMinSize == StoreStartupBlockedWindowLayout.minimumContentSize)
        #expect(window.contentRect(forFrameRect: window.frame).size == StoreStartupBlockedWindowLayout.preferredContentSize)
        #expect(!window.isRestorable)
        #expect(window.styleMask.contains(.resizable))
        #expect(StoreStartupBlockedWindowLayout.maximumContentWidth < StoreStartupBlockedWindowLayout.preferredContentSize.width)

        coordinator.restoreWorkspaceLayoutIfNeeded()

        #expect(window.frame == originalFrame)
        #expect(window.contentMinSize == workspaceMinimumSize)
        #expect(window.isRestorable)
    }

    @Test("recovery window height follows its content within the screen")
    func recoveryWindowHeightFollowsContent() {
        let preferred = StoreStartupBlockedWindowLayout.preferredContentSize.height
        let fitted: (CGFloat, CGFloat, CGFloat) -> CGFloat? = {
            StoreStartupBlockedWindowLayout.fittedContentHeight(for: $0, current: $1, available: $2)
        }
        #expect(fitted(452.3, preferred, 1_000) == 453)
        #expect(fitted(200, preferred, 1_000) == nil)
        #expect(fitted(0, preferred, 1_000) == nil)
        #expect(fitted(2_000, preferred, 700) == 700)
        #expect(fitted(460, 500, 1_000) == nil)
    }

    @MainActor
    @Test(
        "recovery window grows to show its buttons and still restores the workspace frame",
        arguments: [false, true]
    )
    func recoveryWindowGrowsToItsContent(contentUnderTitleBar: Bool) {
        let workspaceFrame = NSRect(x: 80, y: 60, width: 1_360, height: 900)
        var styleMask: NSWindow.StyleMask = [.titled, .closable, .miniaturizable, .resizable]
        if contentUnderTitleBar { styleMask.insert(.fullSizeContentView) }
        let window = NSWindow(contentRect: workspaceFrame, styleMask: styleMask, backing: .buffered, defer: false)
        window.isRestorable = true
        let originalFrame = window.frame
        let coordinator = StoreStartupBlockedWindowConfigurator.Coordinator()
        coordinator.configure(window)
        let compactTop = window.frame.maxY
        let compactWidth = window.frame.width
        // What the recovery content gets: the area below the title bar.
        let visibleHeight: (NSWindow) -> CGFloat = { $0.contentLayoutRect.height }

        coordinator.fit(window, toContentHeight: 460, availableContentHeight: 1_000)
        #expect(visibleHeight(window) == 460)
        #expect(window.frame.maxY == compactTop)
        #expect(window.frame.width == compactWidth)

        coordinator.fit(window, toContentHeight: 380, availableContentHeight: 1_000)
        #expect(visibleHeight(window) == 460)

        coordinator.fit(window, toContentHeight: 2_000, availableContentHeight: 700)
        #expect(visibleHeight(window) == 700)

        coordinator.restoreWorkspaceLayoutIfNeeded()
        #expect(window.frame == originalFrame)
        #expect(window.isRestorable)

        coordinator.fit(window, toContentHeight: 2_000, availableContentHeight: 1_000)
        #expect(window.frame == originalFrame)
    }

    @Test("contention retries are bounded")
    func contentionRetriesAreBounded() {
        #expect(PersistentStoreRetryPolicy.contentionDelays == [0.10, 0.25, 0.50])
        #expect(PersistentStoreRetryPolicy.contentionDelays.reduce(0, +) < 1)
    }

    @Test("registry returns a validated compatible bundle and rejects wrong channel")
    func registryValidatesCandidateBundles() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let registryURL = root.appendingPathComponent("registry.json")
        let bundleURL = try makeBundle(
            root: root,
            name: "ASTRA Dev V12",
            identifier: "com.coral.ASTRA.dev",
            channel: "dev",
            schemaVersion: 12
        )
        let bundle = try #require(Bundle(url: bundleURL))
        let info = AppBuildInfo(
            infoDictionary: bundle.infoDictionary ?? [:],
            bundlePath: bundleURL.path,
            executablePath: bundle.executableURL?.path ?? "unknown"
        )
        try CompatibleASTRABuildRegistry.registerCurrentBuild(
            appInfo: info,
            bundle: bundle,
            registryURL: registryURL,
            now: Date(timeIntervalSince1970: 100)
        )

        let candidate = CompatibleASTRABuildRegistry.compatibleBuild(
            requiredSchemaVersion: 12,
            channel: "dev",
            excludingBundlePath: "/tmp/current.app",
            registryURL: registryURL
        )
        #expect(candidate?.bundlePath == bundleURL.path)
        #expect(CompatibleASTRABuildRegistry.compatibleBuild(
            at: bundleURL,
            requiredSchemaVersion: 12,
            channel: "dev"
        )?.bundlePath == bundleURL.path)
        #expect(CompatibleASTRABuildRegistry.compatibleBuild(
            requiredSchemaVersion: 12,
            channel: "prod",
            excludingBundlePath: "/tmp/current.app",
            registryURL: registryURL
        ) == nil)
    }

    @Test("registry rejects a bundle that only claims the ASTRA channel")
    func registryRejectsSpoofedBundleIdentifier() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let registryURL = root.appendingPathComponent("registry.json")
        let bundleURL = try makeBundle(
            root: root,
            name: "Not ASTRA",
            identifier: "example.not-astra",
            channel: "dev",
            schemaVersion: 12
        )
        let bundle = try #require(Bundle(url: bundleURL))
        let info = AppBuildInfo(
            infoDictionary: bundle.infoDictionary ?? [:],
            bundlePath: bundleURL.path,
            executablePath: bundle.executableURL?.path ?? "unknown"
        )
        try CompatibleASTRABuildRegistry.registerCurrentBuild(
            appInfo: info,
            bundle: bundle,
            registryURL: registryURL
        )

        #expect(CompatibleASTRABuildRegistry.compatibleBuild(
            requiredSchemaVersion: 12,
            channel: "dev",
            excludingBundlePath: "/tmp/current.app",
            registryURL: registryURL
        ) == nil)
    }

    @Test("registry canonicalizes a symlinked launch bundle before persisting")
    func registryCanonicalizesSymlinkedBundle() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let registryURL = root.appendingPathComponent("registry.json")
        let bundleURL = try makeBundle(
            root: root,
            name: "ASTRA Dev V12",
            identifier: "com.coral.ASTRA.dev",
            channel: "dev",
            schemaVersion: 12
        )
        let symlinkURL = root.appendingPathComponent("Current ASTRA Dev.app")
        try FileManager.default.createSymbolicLink(at: symlinkURL, withDestinationURL: bundleURL)
        let symlinkedBundle = try #require(Bundle(url: symlinkURL))
        let info = AppBuildInfo(
            infoDictionary: symlinkedBundle.infoDictionary ?? [:],
            bundlePath: symlinkURL.path,
            executablePath: symlinkedBundle.executableURL?.path ?? "unknown"
        )

        try CompatibleASTRABuildRegistry.registerCurrentBuild(
            appInfo: info,
            bundle: symlinkedBundle,
            registryURL: registryURL
        )

        let record = try #require(CompatibleASTRABuildRegistry.load(registryURL: registryURL).first)
        #expect(record.bundlePath == bundleURL.resolvingSymlinksInPath().standardizedFileURL.path)
        #expect(CompatibleASTRABuildRegistry.compatibleBuild(
            requiredSchemaVersion: 12,
            channel: "dev",
            excludingBundlePath: "/tmp/current.app",
            registryURL: registryURL
        )?.bundlePath == bundleURL.path)
    }

    @Test("registry revalidates an app updated in place before filtering schema")
    func registryRevalidatesUpdatedBundle() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let registryURL = root.appendingPathComponent("registry.json")
        let bundleURL = try makeBundle(
            root: root,
            name: "ASTRA Dev Current",
            identifier: "com.coral.ASTRA.dev",
            channel: "dev",
            schemaVersion: 11
        )
        let oldBundle = try #require(Bundle(url: bundleURL))
        let oldInfo = AppBuildInfo(
            infoDictionary: oldBundle.infoDictionary ?? [:],
            bundlePath: bundleURL.path,
            executablePath: oldBundle.executableURL?.path ?? "unknown"
        )
        try CompatibleASTRABuildRegistry.registerCurrentBuild(
            appInfo: oldInfo,
            bundle: oldBundle,
            registryURL: registryURL
        )
        _ = try makeBundle(
            root: root,
            name: "ASTRA Dev Current",
            identifier: "com.coral.ASTRA.dev",
            channel: "dev",
            schemaVersion: 13
        )

        let candidate = CompatibleASTRABuildRegistry.compatibleBuild(
            requiredSchemaVersion: 12,
            channel: "dev",
            excludingBundlePath: "/tmp/current.app",
            registryURL: registryURL
        )
        #expect(candidate?.bundlePath == bundleURL.path)
        #expect(candidate?.schemaVersion == 13)
    }

    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("astra-store-recovery-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func makeBundle(
        root: URL,
        name: String,
        identifier: String,
        channel: String,
        schemaVersion: Int
    ) throws -> URL {
        let bundleURL = root.appendingPathComponent("\(name).app", isDirectory: true)
        let contentsURL = bundleURL.appendingPathComponent("Contents", isDirectory: true)
        let macOSURL = contentsURL.appendingPathComponent("MacOS", isDirectory: true)
        try FileManager.default.createDirectory(at: macOSURL, withIntermediateDirectories: true)
        let executableURL = macOSURL.appendingPathComponent(name)
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: executableURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executableURL.path)
        let plist: [String: Any] = [
            "CFBundleExecutable": name,
            "CFBundleIdentifier": identifier,
            "CFBundleName": name,
            "CFBundleDisplayName": name,
            "CFBundleShortVersionString": "0.2.0",
            "CFBundleVersion": "20",
            "CFBundlePackageType": "APPL",
            "ASTRAChannel": channel,
            "ASTRASchemaVersion": schemaVersion,
            "ASTRAGitCommit": "candidate",
            "ASTRABuildDate": "2026-07-11T00:00:00Z"
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try data.write(to: contentsURL.appendingPathComponent("Info.plist"))
        return bundleURL
    }
}
