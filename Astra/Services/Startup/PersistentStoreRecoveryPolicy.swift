import Foundation
import ASTRAPersistence

enum PersistentStoreRecoveryAction: Equatable, Sendable {
    /// Sets the current store aside unchanged and opens a new, empty one; the
    /// next launch rebuilds workspaces from their folder mirrors. Offered only
    /// to the process that holds the store lease.
    case startFreshStore
    case openCompatibleBuild(bundlePath: String)
    case locateCompatibleBuild(requiredSchemaVersion: Int)
    case checkForUpdates
    case retry
    case chooseStore
    case revealStore
    case quit
}

struct PersistentStoreRecoveryBlocker: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case incompatible(required: Int, supported: Int)
        case contention
        case leaseConflict
        case corruptionRecoveryFailed
        case unknown
    }

    let kind: Kind
    let title: String
    let message: String
    let technicalDetail: String
    /// In the order shown: the first is the primary button, the second a
    /// visible secondary one, the rest sit in a menu.
    let actions: [PersistentStoreRecoveryAction]

    init(
        kind: Kind = .unknown,
        title: String,
        message: String,
        technicalDetail: String = "",
        actions: [PersistentStoreRecoveryAction] = [.revealStore, .quit]
    ) {
        self.kind = kind
        self.title = title
        self.message = message
        self.technicalDetail = technicalDetail
        self.actions = actions
    }

    /// True when the screen offers something besides looking at the store or
    /// quitting.
    var offersWayForward: Bool {
        actions.contains { $0 != .revealStore && $0 != .quit }
    }

    /// What ASTRA does on its own while this screen is up, without a click.
    var automaticRecovery: PersistentStoreAutomaticRecovery? {
        if kind == .leaseConflict { return .waitForStoreLease }
        if actions.first == .checkForUpdates { return .checkForUpdates }
        return nil
    }
}

enum PersistentStoreAutomaticRecovery: Equatable, Sendable {
    /// Continue as soon as the other copy of ASTRA lets go of the store.
    case waitForStoreLease
    /// Look for an update as the screen appears; installing it stays the
    /// updater's own confirmation.
    case checkForUpdates
}

/// Shown once ASTRA opens after it set a store aside on its own.
struct PersistentStoreRecoveryNotice: Codable, Equatable, Sendable {
    static let title = "ASTRA started with a new store"

    let previousStorePath: String
    let reason: String

    var message: String {
        "ASTRA couldn't open its previous store, so it kept it unchanged and started a new one. Your workspaces and their tasks are rebuilt from your workspace folders. Show Previous Store shows in Finder where the old one is kept."
    }
}

/// When ASTRA may set a store it cannot open aside and start a new one by
/// itself: at most once an hour, so a new store that fails too shows the
/// screen instead of starting another. A record dated in the future counts as
/// recent.
enum PersistentStoreAutomaticNewStorePolicy {
    static let minimumInterval: TimeInterval = 60 * 60

    static func allows(lastAutomaticNewStore: Date?, now: Date) -> Bool {
        guard let lastAutomaticNewStore else { return true }
        return now.timeIntervalSince(lastAutomaticNewStore) >= minimumInterval
    }

    /// Of the preparation failures, only a broken active-store pointer starts
    /// a new store. A failed legacy-store migration stays blocked and
    /// retryable: a new store installs a valid pointer, so later launches
    /// would skip that migration and leave the legacy data behind.
    static func startsNewStore(afterPreparationFailure error: Error) -> Bool {
        (error as? WorkspaceRecoveryService.PersistentStorePreparationError) == .invalidActiveStorePointer
    }

    /// Of the open failures, only an unknown one starts a new store, and
    /// never while a copied legacy store is still being migrated: its
    /// migration must stay blocked and retryable, for the same reason.
    static func startsNewStore(afterOpenFailure decision: PersistentStoreOpenDecision, legacyMigrationPending: Bool) -> Bool {
        decision == .blockedUnknown && !legacyMigrationPending
    }
}

/// Where each action goes on the screen: the first is the primary button; a
/// second that moves forward gets its own button; the rest, looking at the
/// store and quitting included, sit in the menu.
struct PersistentStoreRecoveryActionLayout: Equatable {
    let primary: PersistentStoreRecoveryAction?
    let secondary: PersistentStoreRecoveryAction?
    let menu: [PersistentStoreRecoveryAction]

    init(actions: [PersistentStoreRecoveryAction]) {
        primary = actions.first
        let rest = Array(actions.dropFirst())
        if let next = rest.first, next != .revealStore, next != .quit {
            secondary = next
            menu = Array(rest.dropFirst())
        } else {
            secondary = nil
            menu = rest
        }
    }
}

enum PersistentStoreRetryPolicy {
    static let contentionDelays: [TimeInterval] = [0.10, 0.25, 0.50]
}

/// What a blocked start shows and offers. Every blocker ends in a way forward
/// (except a development binary linked for another channel, which only a
/// rebuild fixes):
/// an update where the channel has an updater, another try where the cause can
/// pass, and, for the process holding the store lease, a new store beside the
/// untouched current one. Nothing here changes the store by itself; the person
/// chooses, and the chosen action never downgrades or deletes the store.
enum PersistentStoreRecoveryPolicy {
    /// Channels whose build can replace itself through the updater.
    static func hasUpdater(channel: String) -> Bool {
        channel == "prod" || channel == "beta"
    }

    static func channelMismatchBlocker(channel: String) -> PersistentStoreRecoveryBlocker {
        PersistentStoreRecoveryBlocker(
            title: "ASTRA build channel mismatch",
            message: "This executable was linked for a different app channel, so ASTRA did not open either channel's data. Install ASTRA again to replace it.",
            technicalDetail: detail(reason: "linked_channel_mismatch"),
            actions: updateIfAvailable(channel: channel) + [.revealStore, .quit]
        )
    }

    static func storeDirectoryBlocker(channel: String, errorType: String) -> PersistentStoreRecoveryBlocker {
        PersistentStoreRecoveryBlocker(
            title: "ASTRA could not prepare its store",
            message: "The persistent-store folder could not be prepared, so ASTRA left existing data unchanged. Check that your Library folder has free space and is writable, then try again.",
            technicalDetail: detail(reason: "store_directory_preparation_failed", ["error_type": errorType]),
            actions: [.retry] + updateIfAvailable(channel: channel) + [.revealStore, .quit]
        )
    }

    static func leaseHeldBlocker(ownerDescription: String) -> PersistentStoreRecoveryBlocker {
        PersistentStoreRecoveryBlocker(
            kind: .leaseConflict,
            title: "ASTRA is already using this store",
            message: "\(ownerDescription) Quit that copy of ASTRA; this one continues on its own as soon as it does.",
            technicalDetail: detail(reason: "store_lease_held"),
            actions: [.retry, .revealStore, .quit]
        )
    }

    static func leaseFailedBlocker(channel: String, errorType: String) -> PersistentStoreRecoveryBlocker {
        PersistentStoreRecoveryBlocker(
            title: "ASTRA could not secure its store",
            message: "The persistent-store ownership lease could not be acquired, so ASTRA left existing data unchanged.",
            technicalDetail: detail(reason: "store_lease_failed", ["error_type": errorType]),
            actions: [.retry] + updateIfAvailable(channel: channel) + [.revealStore, .quit]
        )
    }

    static func storePreparationBlocker(
        channel: String,
        errorType: String,
        holdsStoreLease: Bool
    ) -> PersistentStoreRecoveryBlocker {
        PersistentStoreRecoveryBlocker(
            title: "ASTRA could not safely prepare its store",
            message: "The active store pointer or legacy-store migration was invalid, incomplete, or unavailable. ASTRA left existing data unchanged.",
            technicalDetail: detail(reason: "store_preparation_failed", ["error_type": errorType]),
            actions: wayForward(channel: channel, holdsStoreLease: holdsStoreLease, retry: true, chooseStore: true)
        )
    }

    static func orphanedV12Blocker(channel: String, holdsStoreLease: Bool) -> PersistentStoreRecoveryBlocker {
        PersistentStoreRecoveryBlocker(
            title: "ASTRA preserved an incompatible V12 store",
            message: "ASTRA could not validate a migrated copy, so it left the original store selected and unchanged.",
            technicalDetail: detail(reason: "orphaned_v12_migration_blocked"),
            actions: wayForward(channel: channel, holdsStoreLease: holdsStoreLease, retry: false, chooseStore: true)
        )
    }

    static func contentionBlocker() -> PersistentStoreRecoveryBlocker {
        PersistentStoreRecoveryBlocker(
            kind: .contention,
            title: "The ASTRA store is temporarily unavailable",
            message: "SQLite remained busy after \(PersistentStoreRetryPolicy.contentionDelays.count) automatic retries. Wait for the other operation to finish, then try again.",
            technicalDetail: detail(reason: "store_busy", ["retry_count": String(PersistentStoreRetryPolicy.contentionDelays.count)]),
            actions: [.retry, .revealStore, .quit]
        )
    }

    static func unknownOpenFailureBlocker(
        channel: String,
        holdsStoreLease: Bool = true,
        diagnostics: [String: String] = [:]
    ) -> PersistentStoreRecoveryBlocker {
        PersistentStoreRecoveryBlocker(
            title: "ASTRA could not safely open its store",
            message: "The failure was not proven to be recoverable, so ASTRA left the store unchanged. You can update ASTRA, or keep this store as it is and start with a new one.",
            technicalDetail: detail(reason: "store_open_failed", diagnostics),
            actions: wayForward(channel: channel, holdsStoreLease: holdsStoreLease, retry: true, chooseStore: true)
        )
    }

    static func recoveryFailedBlocker(channel: String, errorType: String) -> PersistentStoreRecoveryBlocker {
        PersistentStoreRecoveryBlocker(
            kind: .corruptionRecoveryFailed,
            title: "ASTRA could not recover its store",
            message: "The original store was left in place. Review the preserved backup before trying recovery again.",
            technicalDetail: detail(reason: "store_recovery_failed", ["error_type": errorType]),
            actions: [.retry] + updateIfAvailable(channel: channel) + [.chooseStore, .revealStore, .quit]
        )
    }

    /// Plugin file and source recovery that could not finish: another launch
    /// may, once the folders are reachable, and a newer build may know how.
    /// A store's identity is its path and inode, so a new store and a chosen
    /// copy both strand an interrupted plugin change journaled against the
    /// current one: its recovery would then block every later launch. While
    /// one is pending (`PluginOperationJournals`), neither is offered.
    static func availableActions(
        _ actions: [PersistentStoreRecoveryAction],
        pluginChangesPending: Bool
    ) -> [PersistentStoreRecoveryAction] {
        guard pluginChangesPending else { return actions }
        return actions.filter { $0 != .startFreshStore && $0 != .chooseStore }
    }

    static let pendingPluginChangesNote = "An interrupted plugin change belongs to this store, so ASTRA won't start a new store or switch to another until it is recovered."

    static func pluginRecoveryBlocker(message: String, technicalDetail: String, channel: String) -> PersistentStoreRecoveryBlocker {
        PersistentStoreRecoveryBlocker(
            title: "A plugin change needs recovery",
            message: message,
            technicalDetail: technicalDetail,
            actions: [.retry] + updateIfAvailable(channel: channel) + [.revealStore, .quit]
        )
    }

    static func requiredSchemaVersion(
        afterOpenFailure assessment: PersistentStoreCompatibilityAssessment,
        supportedSchemaVersion: Int
    ) -> Int {
        if case .requiresNewerReader(let requiredSchemaVersion) = assessment {
            return requiredSchemaVersion
        }
        return supportedSchemaVersion + 1
    }

    static func storeSelectionFailureMessage(
        assessment: PersistentStoreCompatibilityAssessment,
        supportedSchemaVersion: Int
    ) -> String? {
        switch assessment {
        case .compatible:
            return nil
        case .requiresNewerReader(let requiredSchemaVersion):
            return "The selected store requires schema V\(requiredSchemaVersion), but this build supports through V\(supportedSchemaVersion). Choose a newer compatible ASTRA build or a different store."
        case .unknown:
            return "ASTRA could not verify the selected store's schema compatibility, so it left the active store unchanged."
        }
    }

    static func storeSelectionChannelFailureMessage(
        metadata: PersistentStoreCompatibilityMetadata?,
        currentChannel: String
    ) -> String? {
        guard let storeChannel = metadata?.channel,
              storeChannel != currentChannel else { return nil }
        return "The selected store belongs to the \(storeChannel) channel and cannot be activated in the \(currentChannel) channel. Choose a store from this ASTRA channel."
    }

    static func incompatibleBlocker(
        requiredSchemaVersion: Int,
        supportedSchemaVersion: Int,
        channel: String,
        compatibleBundlePath: String?,
        holdsStoreLease: Bool = true
    ) -> PersistentStoreRecoveryBlocker {
        var actions: [PersistentStoreRecoveryAction] = []
        if let compatibleBundlePath {
            actions.append(.openCompatibleBuild(bundlePath: compatibleBundlePath))
        } else if channel == "dev" {
            actions.append(.locateCompatibleBuild(requiredSchemaVersion: requiredSchemaVersion))
        }
        actions += wayForward(channel: channel, holdsStoreLease: holdsStoreLease, retry: false, chooseStore: true)
        return PersistentStoreRecoveryBlocker(
            kind: .incompatible(required: requiredSchemaVersion, supported: supportedSchemaVersion),
            title: "This ASTRA build is older than the store",
            message: "The store requires schema V\(requiredSchemaVersion), but this build supports through V\(supportedSchemaVersion). ASTRA left the store unchanged.",
            technicalDetail: detail(reason: "store_requires_newer_build", [
                "required_schema": String(requiredSchemaVersion),
                "supported_schema": String(supportedSchemaVersion)
            ]),
            actions: actions
        )
    }

    /// Update, then a new store beside the current one, then another try and
    /// another store, then the store itself and quitting.
    private static func wayForward(
        channel: String,
        holdsStoreLease: Bool,
        retry: Bool,
        chooseStore: Bool
    ) -> [PersistentStoreRecoveryAction] {
        var actions = updateIfAvailable(channel: channel)
        if holdsStoreLease { actions.append(.startFreshStore) }
        if retry { actions.append(.retry) }
        if chooseStore { actions.append(.chooseStore) }
        return actions + [.revealStore, .quit]
    }

    private static func updateIfAvailable(channel: String) -> [PersistentStoreRecoveryAction] {
        hasUpdater(channel: channel) ? [.checkForUpdates] : []
    }

    static let freshStoreConfirmation = "ASTRA keeps the current store exactly as it is and opens a new, empty one. When it restarts, it rebuilds the workspaces and tasks it finds in your workspace folders. Anything saved only in the current store stays there, and Choose Another Store… can bring it back later."

    /// What "Copy Details" copies and the screen always shows: build, channel,
    /// schema and macOS first, then the blocker's own detail.
    static func diagnosticReport(
        blocker: PersistentStoreRecoveryBlocker,
        version: String,
        build: String,
        channel: String,
        schemaVersion: Int,
        osVersion: String
    ) -> String {
        let header = "ASTRA \(version) (\(build)) channel=\(channel) schema=V\(schemaVersion) macOS \(osVersion)"
        let detail = blocker.technicalDetail.isEmpty ? "reason=unspecified" : blocker.technicalDetail
        return header + "\n" + detail
    }

    /// `reason=…` first, then sorted `key=value` pairs: error domains, codes
    /// and types only, never paths or messages, so a screenshot is safe to share.
    static func detail(reason: String, _ fields: [String: String] = [:]) -> String {
        (["reason=\(reason)"] + fields.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" })
            .joined(separator: " ")
    }
}
