import Foundation
import Security
import AstraObjCSupport
import ASTRACore

/// The structured form of the `keychain.unavailable` log line.
///
/// The Obj-C layer already distinguishes the two ways the dedicated keychain
/// becomes unopenable, and the distinction decides what the user should do:
/// `errSecItemNotFound` means the bootstrap item is gone, `errSecAuthFailed` /
/// `errSecInteractionNotAllowed` mean it is there and this binary was refused
/// it by the ACL partition list. Until now that difference reached exactly one
/// place — a warning line in the log — while the UI said "Allow ASTRA to access
/// its Keychain item, then retry" for both. Production ran 17 days of
/// `status=-25293` behind 13 silent credential-save failures with nothing on
/// screen naming the keychain at all.
public struct AstraKeychainFailureReport: Equatable, Sendable {
    /// What the person in front of the app can actually do about it.
    ///
    /// Defined in `ASTRACore` so it can also be an outcome the UI is handed by
    /// the write itself, rather than something the UI has to go and fetch from
    /// a shared slot afterwards. Aliased rather than moved so every existing
    /// `AstraKeychainFailureReport.Diagnosis` spelling still reads correctly.
    public typealias Diagnosis = KeychainWriteDiagnosis

    /// Which step failed, e.g. `bootstrap-password`. A fixed set of identifiers
    /// from the Obj-C layer; never a path, account, or secret.
    public let stage: String
    public let status: OSStatus
    /// Failures folded into this report since the last drain. Large counts are
    /// the signature of a degraded keychain being retried per credential.
    public let suppressedCount: Int

    public var diagnosis: Diagnosis {
        switch status {
        case errSecAuthFailed, errSecInteractionNotAllowed: return .accessDenied
        // Stage-gated on purpose. `bootstrap-password` is the one stage that
        // reports -25300 to mean "the file is on disk and its key is gone", and
        // that is the only reading `.notConfigured`'s remedy — an explanation,
        // no retry — is correct for. The same status from any other stage is a
        // different fact about a different item, and the honest answer is that
        // this app cannot turn it into advice.
        case errSecItemNotFound where stage == "bootstrap-password": return .notConfigured
        default: return .unknown
        }
    }

    /// Parses `stage=… status=… suppressed=…` as emitted by
    /// `AstraSecureKeychain.takeLastKeychainFailureReport`. Returns `nil` for
    /// anything that does not carry a stage and a status, so a format change in
    /// the Obj-C layer degrades to "no diagnosis" rather than to a wrong one.
    public init?(rawReport: String) {
        var parsed: [String: String] = [:]
        for component in rawReport.split(separator: " ") {
            let pair = component.split(separator: "=", maxSplits: 1)
            guard pair.count == 2 else { continue }
            parsed[String(pair[0])] = String(pair[1])
        }
        guard let stage = parsed["stage"], !stage.isEmpty,
              let rawStatus = parsed["status"], let status = Int32(rawStatus)
        else { return nil }
        self.stage = stage
        self.status = status
        suppressedCount = parsed["suppressed"].flatMap(Int.init) ?? 0
    }
}

/// Single internal chokepoint for storing ASTRA's *own* secrets (connector and
/// skill credentials). Routes them into a dedicated keychain file — separate
/// from the user's `login.keychain-db` — so they are never inside the encrypted
/// login-keychain blob the sandboxed Copilot/agent process is granted read
/// access to (which only needs the gh GitHub token).
///
/// `KeychainService` and `KeychainSecretStore` both delegate here, so the
/// storage location is defined in exactly one place. The low-level keychain work
/// (and the deliberate use of the deprecated file-keychain API) lives in
/// `AstraSecureKeychain` (Obj-C); this layer only supplies the channel-derived
/// keychain path + bootstrap service.
///
/// All operations fail closed: if the dedicated keychain cannot be created /
/// opened / unlocked, writes return `false` and reads return `nil` rather than
/// silently falling back to `login.keychain-db`.
public enum AstraSecureKeychainStore {

    /// Test-only redirect of the dedicated keychain file path. Task-local so a
    /// test can point the store at a throwaway keychain without touching the real
    /// per-channel file and without leaking the override to concurrently-running
    /// tests. `nil` in production → the channel's real keychain path.
    @TaskLocal static var keychainPathOverride: String?

    /// Test-only redirect of the login-keychain bootstrap service (paired with
    /// `keychainPathOverride`). `nil` in production.
    @TaskLocal static var bootstrapServiceOverride: String?

    // The three values below are fixed for the lifetime of the process — they
    // derive from the bundle's Info.plist, the environment, and the home
    // directory — but they used to be recomputed on every single call. Each
    // rebuilt `AppChannel.current` (an Info.plist lookup plus a full
    // `ProcessInfo.environment` dictionary), and `isRunningTests` built that
    // dictionary a second time. That is pure Swift overhead paid per credential
    // lookup, and the callers above this layer issue them in the hundreds:
    // `CapabilitySetupCopier.copySetup` alone is over a hundred loads.
    private static let channelKeychainPath = AppChannel.current.astraKeychainPath
    private static let channelBootstrapService = AppChannel.current.astraKeychainBootstrapService

    private static var keychainPath: String {
        keychainPathOverride ?? channelKeychainPath
    }

    static var oauthSessionLockDirectory: URL {
        URL(fileURLWithPath: keychainPath + ".oauth-locks", isDirectory: true)
    }

    private static var bootstrapService: String {
        bootstrapServiceOverride ?? channelBootstrapService
    }

    /// The overrides alone are not enough. Creating a keychain whose bootstrap
    /// password no test installed stores a new one in the developer's login
    /// keychain, and nothing removes it. A keychain file that exists is only
    /// opened, so a read of one is allowed.
    static var isUsingExplicitTestKeychain: Bool {
        guard let path = keychainPathOverride, bootstrapServiceOverride != nil else { return false }
        return hasInstalledTestPassword || FileManager.default.fileExists(atPath: path)
    }

    static var shouldBlockUnscopedTestKeychainAccess: Bool {
        isRunningTests && !isUsingExplicitTestKeychain
    }

    /// Stricter than a read: a save repairs a damaged file by creating a new one.
    private static var shouldBlockTestKeychainWrite: Bool {
        isRunningTests && !hasInstalledTestPassword
    }

    private static var hasInstalledTestPassword: Bool {
        guard keychainPathOverride != nil, let service = bootstrapServiceOverride else { return false }
        return AstraSecureKeychain.hasTestBootstrapPasswordOverride(forService: service)
    }

    private static let isRunningTests: Bool = {
        // SwiftPM's test helper is ad-hoc signed separately from ASTRA.app. If
        // it creates the real per-channel keychain/bootstrap item, ASTRA cannot
        // reliably read that item later. Tests that exercise Keychain behavior
        // must use the task-local temp keychain overrides above.
        let processName = ProcessInfo.processInfo.processName
        return processName == "swiftpm-testing-helper"
            || ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
    }()

    // MARK: - CRUD

    @discardableResult
    public static func save(
        service: String,
        account: String,
        value: String,
        label: String?,
        allowUserInteraction: Bool = false
    ) -> Bool {
        saveReportingFailure(
            service: service,
            account: account,
            value: value,
            label: label,
            allowUserInteraction: allowUserInteraction
        ).didWrite
    }

    /// `save`, but it hands back the diagnosis behind a failure.
    ///
    /// Use this wherever a human is waiting on the answer. The Obj-C layer keeps
    /// one process-global failure slot and the drain that reads it is destructive,
    /// so between a failing write and the view that explains it, any other
    /// failing write — or any of the batch drains on the startup,
    /// workspace-setup and capability-install paths — can replace or empty it.
    /// The window is small and the consequence is quiet: the credential sheet
    /// tells the user to grant Keychain access when the real problem was a
    /// missing bootstrap item, or vice versa, and the remedy it offers cannot
    /// work. Holding the write and its drain together under `writeLock` closes
    /// it.
    public static func saveReportingFailure(
        service: String,
        account: String,
        value: String,
        label: String?,
        allowUserInteraction: Bool = false
    ) -> KeychainWriteOutcome {
        guard !shouldBlockTestKeychainWrite else { return .failed(diagnosis: nil) }
        guard !mainThreadSeesClosedKeychain else { return .failed(diagnosis: nil) }
        writeLock.lock()
        defer { writeLock.unlock() }
        let saved: Bool
        if allowUserInteraction {
            saved = AstraSecureKeychain.saveSecretAllowingUserInteraction(
                value,
                forAccount: account,
                service: service,
                label: label,
                keychainPath: keychainPath,
                bootstrapService: bootstrapService
            )
        } else {
            saved = AstraSecureKeychain.saveSecret(
                value,
                forAccount: account,
                service: service,
                label: label,
                keychainPath: keychainPath,
                bootstrapService: bootstrapService
            )
        }
        guard !saved else { return .written }
        // Drain here, at the one chokepoint every write passes through,
        // rather than at each caller — a new writer then cannot be silent by
        // omission. Before this the only drains were on the startup,
        // workspace_setup and capability_install paths, so eleven
        // consecutive connector failures on 2026-08-17 logged
        // `keychain.save_failed scope=connector` eleven times and not one
        // `keychain.unavailable`; the -25293 behind them had to be
        // recovered from securityd's own log. A failed write is the one
        // moment the app knows something is wrong *and* knows a human is
        // waiting on it.
        //
        // Accepted cost: `suppressed=` stops being additive across scopes,
        // since this competes with the other drains for one process-global
        // counter. Attributing a failure when it happens is worth more than
        // a hoarded count.
        return .failed(diagnosis: drainPendingKeychainFailureLocked(scope: "keychain_write")?.diagnosis)
    }

    /// Complete session bundles require an in-place item update: ordinary
    /// credential saves intentionally replace ACLs through delete/add.
    public static func saveAtomically(service: String, account: String, value: String,
                                      label: String?, allowUserInteraction: Bool = false) -> Bool {
        guard !shouldBlockTestKeychainWrite else { return false }
        guard !mainThreadSeesClosedKeychain else { return false }
        writeLock.lock()
        defer { writeLock.unlock() }
        let saved = AstraSecureKeychain.replaceSecretAtomically(value, forAccount: account, service: service,
            label: label, keychainPath: keychainPath, bootstrapService: bootstrapService,
            allowUserInteraction: allowUserInteraction)
        if !saved { _ = drainPendingKeychainFailureLocked(scope: "oauth_session_write") }
        return saved
    }

    /// A missing item is not an unreadable vault or bootstrap password.
    /// The status belongs to this read, never a shared last-error slot.
    public static func read(service: String, account: String, allowUserInteraction: Bool = false) -> SecretReadOutcome {
        guard !shouldBlockUnscopedTestKeychainAccess else { return .unavailable }
        guard !mainThreadSeesClosedKeychain else { return .unavailable }
        var status: OSStatus = errSecNotAvailable
        let value = AstraSecureKeychain.secret(forAccount: account, service: service,
            keychainPath: keychainPath, bootstrapService: bootstrapService, status: &status,
            allowUserInteraction: allowUserInteraction)
        switch status {
        case errSecSuccess: return value.map(SecretReadOutcome.value) ?? .unavailable
        case errSecItemNotFound: return .missing
        default: return .unavailable
        }
    }

    // MARK: - Interactive access off the main thread

    /// Whether this process holds the keychain open, so that an access asks
    /// macOS nothing. A read that may not ask never raises the access dialog.
    public static var isOpen: Bool {
        read(service: accessProbeService, account: accessProbeAccount) != .unavailable
    }

    /// What an interactive open ended with.
    public enum InteractiveOpenOutcome: Equatable, Sendable {
        case open
        /// macOS's dialog was refused, or the keychain cannot be opened.
        /// `diagnosis` is what a failed write would have reported.
        case refused(diagnosis: KeychainWriteDiagnosis?)

        public var isOpen: Bool { self == .open }
    }

    /// Opens the keychain with macOS's access dialog allowed, on a thread of
    /// its own, and returns once macOS has answered or had nothing to ask.
    ///
    /// The first access a build has not been allowed yet makes macOS show a
    /// dialog, and the call that asked does not return until the person
    /// answers. Asked from the main thread, the app is frozen for as long as
    /// the dialog is up. Once this succeeds the keychain stays open for the
    /// session (`AstraSecureKeychain` caches the handle), so an interactive
    /// save that follows on the main actor asks nothing. When it is refused
    /// the dialog has been offered once: the caller reports the failure from
    /// the diagnosis and does not write, so nothing asks again.
    ///
    /// `AstraSecureKeychain` holds its lock for as long as the dialog is up.
    /// The main thread does not wait behind it: until the open settles it
    /// sees a closed keychain (`mainThreadSeesClosedKeychain`).
    public static func openAllowingUserInteraction() async -> InteractiveOpenOutcome {
        guard !shouldBlockUnscopedTestKeychainAccess else { return .refused(diagnosis: nil) }
        // Resolved here, on the calling task: a test's vault is task-local.
        let path = keychainPath, bootstrap = bootstrapService
        let service = accessProbeService, account = accessProbeAccount
        return await sharedInteractiveOpen(
            path: path,
            alreadyOpen: {
                var status: OSStatus = errSecNotAvailable
                _ = AstraSecureKeychain.secret(forAccount: account, service: service,
                    keychainPath: path, bootstrapService: bootstrap, status: &status)
                // Nothing is stored under the probe, so "not found" is the open keychain answering.
                return status == errSecSuccess || status == errSecItemNotFound
            },
            open: {
                // The attempt and the drain of its failure stay together, as a
                // failed write's do (`saveReportingFailure`).
                writeLock.lock()
                defer { writeLock.unlock() }
                var status: OSStatus = errSecNotAvailable
                _ = AstraSecureKeychain.secret(forAccount: account, service: service,
                    keychainPath: path, bootstrapService: bootstrap, status: &status,
                    allowUserInteraction: true)
                if status == errSecSuccess || status == errSecItemNotFound { return .open }
                return .refused(diagnosis: drainPendingKeychainFailureLocked(scope: "keychain_open")?.diagnosis)
            })
    }

    /// One interactive open per keychain: callers that overlap share it and
    /// its answer.
    ///
    /// On the main actor, so that registering the open cannot interleave with
    /// a keychain call made from the main thread. Such a call either returns
    /// before the open is registered, and so before the thread that will hold
    /// the lock exists, or finds the open registered and does not wait. The
    /// entry is removed on the main actor before any caller resumes, so the
    /// save that follows `.open` finds the keychain open, not in flight.
    @MainActor
    static func sharedInteractiveOpen(
        path: String,
        alreadyOpen: @MainActor () -> Bool,
        open: @escaping @Sendable () -> InteractiveOpenOutcome
    ) async -> InteractiveOpenOutcome {
        if let running = interactiveOpens[path] { return await running.value }
        // Already open: nothing to ask, and nothing for the main thread to miss.
        if alreadyOpen() { return .open }
        let running = Task { @MainActor in
            let outcome = await onOwnThread(open)
            interactiveOpens[path] = nil
            NotificationCenter.default.post(name: interactiveOpenDidEnd, object: path)
            return outcome
        }
        interactiveOpens[path] = running
        return await running.value
    }

    /// Posted on the main actor when an interactive open ends, once the main
    /// thread is answered by the keychain again and before any caller resumes.
    /// Its object is the keychain's path. Whatever a screen read while the open
    /// was in flight was the closed answer, in any window and whichever screen
    /// started it, so a screen that keeps such a read takes it again on this.
    public static let interactiveOpenDidEnd = Notification.Name("AstraSecureKeychainStore.interactiveOpenDidEnd")

    /// An interactive open of this keychain is in flight, so the main thread
    /// is being answered as a closed keychain: not the moment to keep a read.
    @MainActor public static var hasInteractiveOpenInFlight: Bool {
        interactiveOpens[keychainPath] != nil
    }

    /// Runs blocking keychain work on a thread of its own: not the main
    /// thread, and not one the cooperative pool needs back.
    static func onOwnThread<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            Thread.detachNewThread { continuation.resume(returning: work()) }
        }
    }

    /// The interactive open in flight for each keychain path, if any.
    @MainActor private static var interactiveOpens: [String: Task<InteractiveOpenOutcome, Never>] = [:]

    @MainActor
    static func isInteractiveOpenInFlight(_ path: String) -> Bool {
        interactiveOpens[path] != nil
    }

    /// While an interactive open is in flight the keychain is not open yet,
    /// and `AstraSecureKeychain` holds its lock until macOS's dialog is
    /// answered. A call from the main thread would wait behind that lock: a
    /// frozen app, behind a dialog. Until the open settles the main thread
    /// gets what a closed keychain answers, which is what it answered a
    /// moment before the dialog went up: a read finds nothing available, a
    /// write or a delete fails, no failure report is taken. Writes are
    /// included so that a read that found nothing is never followed by a
    /// write that lands. Other threads wait, as they always did.
    private static var mainThreadSeesClosedKeychain: Bool {
        guard Thread.isMainThread else { return false }
        let path = keychainPath
        return MainActor.assumeIsolated { interactiveOpens[path] != nil }
    }

    /// Nothing is stored under this item: reading it only opens the keychain.
    private static let accessProbeService = "\(AppChannel.current.keychainConnectorPrefix)-access-probe"
    private static let accessProbeAccount = "open"

    public static func load(service: String, account: String) -> String? {
        guard !shouldBlockUnscopedTestKeychainAccess else { return nil }
        guard !mainThreadSeesClosedKeychain else { return nil }
        return AstraSecureKeychain.secret(
            forAccount: account,
            service: service,
            keychainPath: keychainPath,
            bootstrapService: bootstrapService
        )
    }

    @discardableResult
    public static func delete(service: String, account: String) -> Bool {
        guard !shouldBlockUnscopedTestKeychainAccess else { return false }
        guard !mainThreadSeesClosedKeychain else { return false }
        return AstraSecureKeychain.deleteSecret(
            forAccount: account,
            service: service,
            keychainPath: keychainPath,
            bootstrapService: bootstrapService
        )
    }

    @discardableResult
    public static func deleteAll(service: String) -> Bool {
        guard !shouldBlockUnscopedTestKeychainAccess else { return false }
        guard !mainThreadSeesClosedKeychain else { return false }
        return AstraSecureKeychain.deleteAllSecrets(
            forService: service,
            keychainPath: keychainPath,
            bootstrapService: bootstrapService
        )
    }

    public static func exists(service: String, account: String) -> Bool {
        guard !shouldBlockUnscopedTestKeychainAccess else { return false }
        guard !mainThreadSeesClosedKeychain else { return false }
        return AstraSecureKeychain.hasSecret(
            forAccount: account,
            service: service,
            keychainPath: keychainPath,
            bootstrapService: bootstrapService
        )
    }

    // MARK: - Migration & diagnostics

    /// One-time, idempotent move of any legacy items for `service` from the login
    /// keychain into the dedicated keychain. Returns the number of items moved
    /// (`0` when there was nothing to migrate, `-1` on a hard failure). Driven
    /// per-entity from the existing launch migration hooks.
    ///
    /// Takes `writeLock` because a migration *is* a write: it opens the
    /// dedicated keychain and copies items into it, and every one of those
    /// steps can leave a report in the same process-global slot a connector
    /// save is about to drain. Startup runs one of these per connector and per
    /// skill while the credential sheet is reachable, so the overlap is not
    /// hypothetical — an unlocked migration could hand the sheet a stage from
    /// some unrelated skill's legacy item, or consume the report the sheet was
    /// waiting for and leave it with nothing to explain.
    @discardableResult
    public static func migrateServiceFromLoginKeychain(service: String) -> Int {
        guard !shouldBlockTestKeychainWrite else { return -1 }
        guard !mainThreadSeesClosedKeychain else { return -1 }
        writeLock.lock()
        defer { writeLock.unlock() }
        return AstraSecureKeychain.migrateService(
            fromLoginKeychain: service,
            keychainPath: keychainPath,
            bootstrapService: bootstrapService
        )
    }

    /// Whether the login keychain still holds an item for `service` (optionally a
    /// specific `account`). Used by tests that assert ASTRA secrets are not left
    /// behind in `login.keychain-db`.
    public static func loginKeychainContains(service: String, account: String? = nil) -> Bool {
        guard !shouldBlockUnscopedTestKeychainAccess else { return false }
        return AstraSecureKeychain.loginKeychainContainsService(service, account: account)
    }

    // MARK: - Write serialization

    /// Serializes a write with the drain that explains it, and each drain with
    /// every other one.
    ///
    /// `AstraSecureKeychain.takeLastFailureReport()` empties a process-global
    /// slot, so two failures racing to it produce one report claimed by the
    /// wrong write and one write with no report at all. Coarse on purpose: the
    /// contention here is a handful of user-initiated credential writes, and an
    /// interactive one is already blocking the thread that started it on
    /// securityd's dialog.
    ///
    /// Held by everything that writes and by every drain: `saveReportingFailure`,
    /// `migrateServiceFromLoginKeychain`, `logPendingKeychainFailure`. Reads and
    /// deletes still do not take it, and that is a judgement rather than a
    /// guarantee — a failing *open* on a read does fill the slot. What it can
    /// only ever say is "this keychain will not open", the one diagnosis that is
    /// true for every caller at once, so a read stealing it does not misattribute
    /// anything. A migration's failures are per-item and name a stage that has
    /// nothing to do with the connector waiting on the sheet, which is why that
    /// one had to come inside.
    private static let writeLock = NSLock()

    /// Emits `keychain.unavailable` if the dedicated keychain has failed to open
    /// since this was last called, and returns the diagnosis behind it.
    ///
    /// "Fails closed" is the right behavior for a read, but on its own it is
    /// indistinguishable from "the user never configured this". When the
    /// keychain itself is unopenable that mistake is made for *every* credential
    /// at once: connectors show as unconfigured, capability setup finds nothing
    /// to copy, and enabling a provider fails with a message about a missing
    /// key. Nothing in the log said the keychain was the cause, because the
    /// Obj-C layer swallowed every OSStatus. This is the one line that says so.
    ///
    /// Call it after a batch of keychain work rather than per lookup — the
    /// report already carries the suppressed-attempt count, and draining it here
    /// keeps a degraded keychain from writing a log line per credential.
    @discardableResult
    public static func logPendingKeychainFailure(scope: String) -> AstraKeychainFailureReport? {
        // Taken once the open settles: its thread holds `writeLock` until then.
        guard !mainThreadSeesClosedKeychain else { return nil }
        writeLock.lock()
        defer { writeLock.unlock() }
        return drainPendingKeychainFailureLocked(scope: scope)
    }

    /// The body of `logPendingKeychainFailure`, for callers already holding
    /// `writeLock`. `NSLock` is not recursive, so the split is the point: a
    /// failing write needs the drain to happen inside the same critical section
    /// as the write, and every other caller needs it to take the lock first.
    @discardableResult
    private static func drainPendingKeychainFailureLocked(scope: String) -> AstraKeychainFailureReport? {
        // Obj-C `takeLastKeychainFailureReport`; Swift drops the redundant
        // "Keychain", as it does for `secretForAccount:` → `secret(forAccount:)`.
        guard let report = AstraSecureKeychain.takeLastFailureReport() else { return nil }
        // `report` is `stage=… status=… suppressed=…` built from an OSStatus and
        // a fixed set of stage names. It never contains a secret, an account, or
        // a path, so it is safe to log verbatim.
        AuditLoggingSeam.required.audit(.keychainUnavailable, category: "Keychain", fields: [
            "scope": scope,
            "detail": report
        ], level: .warning)
        // Returned to the caller that owns the write, and kept nowhere else: a
        // remembered copy would let a keychain that has since recovered keep
        // explaining unrelated failures, and the sheet no longer reads one.
        return AstraKeychainFailureReport(rawReport: report)
    }
}
