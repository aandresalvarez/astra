import Foundation
import Darwin
import ASTRACore
import ASTRAModels

/// How aggressively ASTRA wraps provider CLI processes in a macOS Seatbelt
/// (`sandbox-exec`) profile.
///
/// - `off`: never wrap.
/// - `bestEffort`: wrap when the platform supports it; if the sandbox cannot be
///   applied (e.g. `sandbox-exec` missing, no execution path), log a fallback
///   and run unconfined rather than failing the task.
/// - `strict`: wrap always; if the sandbox cannot be applied, fail the run
///   closed instead of running unconfined.
enum ExecutionSandboxEnforcement: String, Codable, Sendable, CaseIterable, Identifiable {
    case off
    case bestEffort = "best_effort"
    case strict

    var id: String { rawValue }

    /// Tolerant parser so an unknown/legacy stored value defaults to the safe
    /// best-effort behavior rather than silently disabling the sandbox.
    static func normalized(_ rawValue: String?) -> ExecutionSandboxEnforcement {
        guard let rawValue else { return .bestEffort }
        let normalized = rawValue
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "-", with: "_")
            .replacingOccurrences(of: " ", with: "_")
        switch normalized {
        case "off", "disabled", "none":
            return .off
        case "strict", "enforced":
            return .strict
        case "best_effort", "besteffort", "default":
            return .bestEffort
        default:
            return ExecutionSandboxEnforcement(rawValue: normalized) ?? .bestEffort
        }
    }

    var displayName: String {
        switch self {
        case .off: "Off"
        case .bestEffort: "Best effort"
        case .strict: "Strict"
        }
    }

    var helpText: String {
        switch self {
        case .off:
            "Agent processes run without ASTRA's OS sandbox. ASTRA's in-app permission and privacy checks still apply."
        case .bestEffort:
            "Confine agent file writes to the workspace using macOS Seatbelt. If the sandbox can't be applied, the run continues unconfined and is logged, except Antigravity below Auto, which is blocked because its own sandbox doesn't cover file writes."
        case .strict:
            "Require the macOS Seatbelt sandbox. If it can't be applied, the run is blocked."
        }
    }
}

/// How the Seatbelt profile treats filesystem reads. This is intentionally
/// separate from `ExecutionSandboxEnforcement`: Best Effort can audit read-scope
/// misses without breaking provider runs, while Strict always enforces them.
enum ExecutionSandboxReadScope: String, Codable, Sendable, CaseIterable, Identifiable {
    case open
    case audit
    case enforce

    var id: String { rawValue }

    static func normalized(_ rawValue: String?) -> ExecutionSandboxReadScope {
        guard let rawValue else { return .audit }
        let normalized = rawValue
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "-", with: "_")
            .replacingOccurrences(of: " ", with: "_")
        switch normalized {
        case "open", "write_only", "writeonly", "off", "disabled":
            return .open
        case "audit", "report", "observe", "monitor":
            return .audit
        case "enforce", "enforced", "strict":
            return .enforce
        default:
            return ExecutionSandboxReadScope(rawValue: normalized) ?? .audit
        }
    }

    var displayName: String {
        switch self {
        case .open: "Open"
        case .audit: "Audit"
        case .enforce: "Enforce"
        }
    }

    var helpText: String {
        switch self {
        case .open:
            "Sandboxed agents keep broad filesystem reads except privacy-sensitive media and app roots; writes remain workspace-scoped."
        case .audit:
            "Sandboxed agents keep broad reads and only report strict-scope misses to the macOS system log — ASTRA does not capture them — while hard-blocking privacy-sensitive media and app roots unless explicitly granted."
        case .enforce:
            "Sandboxed agents can read only explicit workspace/input paths, provider state, ASTRA task folders, temporary paths, and system/toolchain roots."
        }
    }
}

enum ExecutionSandboxResolutionReason: String, Codable, Sendable, Equatable {
    case autonomousPrivacyBoundary = "auto_privacy_boundary"
    case readOnlyInputBoundary = "read_only_input_boundary"

    var displayText: String {
        switch self {
        case .autonomousPrivacyBoundary:
            "Auto requires ASTRA's strict privacy sandbox."
        case .readOnlyInputBoundary:
            "Read-only task inputs require a fail-closed integrity boundary."
        }
    }
}

struct ExecutionSandboxResolution: Sendable, Equatable {
    var storedEnforcement: ExecutionSandboxEnforcement
    var effectiveSettings: ExecutionSandboxSettings
    var reason: ExecutionSandboxResolutionReason?

    var effectiveSummary: String {
        if let reason {
            return "Effective: \(effectiveSettings.enforcement.displayName). \(reason.displayText)"
        }
        return "Effective: \(effectiveSettings.enforcement.displayName)."
    }
}

/// Resolved configuration for a single sandbox decision. Pure value type so the
/// decision logic is testable without touching `UserDefaults`.
struct ExecutionSandboxSettings: Sendable, Equatable {
    var enforcement: ExecutionSandboxEnforcement
    /// Runtimes ASTRA wraps with its own Seatbelt profile. Providers whose own OS
    /// sandbox confines file writes (Codex, Cursor) are excluded by default to
    /// avoid double-confinement breakage; they enforce via their own flags.
    var wrappedRuntimes: Set<AgentRuntimeID>
    /// Whether the profile permits outbound network. The provider CLI itself
    /// makes the model-API calls, so this stays `true` for normal runs; set
    /// `false` only for an explicit offline/locked mode.
    var allowNetwork: Bool
    /// Whether runtime filesystem reads are open, audited against the strict
    /// allowlist, or enforced by the Seatbelt profile.
    var readScope: ExecutionSandboxReadScope
    /// Runtimes whose run must be blocked, not run unconfined, when the wrap
    /// cannot be applied even under best-effort. See `failClosedRuntimes(...)`.
    var failClosedRuntimes: Set<AgentRuntimeID>

    /// Providers without an OS sandbox that confines file writes — wrapped by
    /// default. Antigravity is here because its `--sandbox` only restricts the
    /// terminal: its file-write tool is unconfined, so below Auto a write outside
    /// the workspace succeeded and ASTRA's guard could only report it afterwards.
    /// Its terminal sandbox nests inside ASTRA's profile (verified against the
    /// real `agy`: a shell write in the workspace works, one outside is denied).
    static let defaultWrappedRuntimes: Set<AgentRuntimeID> =
        [.claudeCode, .copilotCLI, .openCodeCLI, .antigravityCLI]

    /// Providers that ship their own OS sandbox over file writes (enforced via per-run flags).
    /// Excluded by default to avoid double-confinement breakage; the user can
    /// opt in to layer ASTRA's Seatbelt over them for defense-in-depth.
    static let nativeSandboxRuntimes: Set<AgentRuntimeID> = [.codexCLI, .cursorCLI]

    /// Providers that drop their own confinement in autonomous mode (the
    /// `--dangerously-bypass…` / `--force --sandbox disabled` /
    /// `--dangerously-skip-permissions` flags) AND are not wrapped by default.
    /// In autonomous, their native sandbox is off, so ASTRA must wrap them or
    /// the most dangerous mode runs with no kernel boundary at all. Because the
    /// provider sandbox is bypassed here, wrapping is NOT double-confinement.
    static let autonomousForcedWrapRuntimes: Set<AgentRuntimeID> =
        nativeSandboxRuntimes.union([.openCodeCLI, .antigravityCLI])

    /// Single source of truth for the unset-defaults behavior. `current(...)`
    /// (which reads `UserDefaults`) and the `SettingsView` `@AppStorage`
    /// declarations both derive their defaults from these, so the resolved
    /// behavior and the UI's initial state cannot drift apart.
    static let defaultEnforcement: ExecutionSandboxEnforcement = .bestEffort
    static let defaultAllowNetwork = true
    static let defaultLayerNativeProviders = false
    static let defaultReadScope: ExecutionSandboxReadScope = .audit

    init(
        enforcement: ExecutionSandboxEnforcement,
        wrappedRuntimes: Set<AgentRuntimeID> = ExecutionSandboxSettings.defaultWrappedRuntimes,
        allowNetwork: Bool = ExecutionSandboxSettings.defaultAllowNetwork,
        readScope: ExecutionSandboxReadScope? = nil,
        failClosedRuntimes: Set<AgentRuntimeID> = []
    ) {
        self.enforcement = enforcement
        self.wrappedRuntimes = wrappedRuntimes
        self.allowNetwork = allowNetwork
        self.readScope = readScope ?? Self.defaultReadScope(for: enforcement)
        self.failClosedRuntimes = failClosedRuntimes
    }

    /// Runtimes for which the wrap is the only thing that makes Ask mean
    /// anything. Antigravity's own sandbox does not reach its file-write tool,
    /// so below Auto, running it unconfined is Auto in all but name: the guard
    /// can only report a write after it happened. Best-effort therefore blocks
    /// these runs instead of falling back. Auto is exempt (the user chose to
    /// drop the gates), strict already blocks, and Off is the user's call.
    static func failClosedRuntimes(
        enforcement: ExecutionSandboxEnforcement,
        permissionPolicy: PermissionPolicy
    ) -> Set<AgentRuntimeID> {
        guard enforcement == .bestEffort, permissionPolicy != .autonomous else { return [] }
        return [.antigravityCLI]
    }

    func shouldWrap(runtime: AgentRuntimeID) -> Bool {
        enforcement != .off && wrappedRuntimes.contains(runtime)
    }

    func applyingAdmissionSnapshot(
        _ snapshot: ExecutionSandboxEnforcement?,
        permissionPolicy: PermissionPolicy
    ) -> ExecutionSandboxSettings {
        guard let snapshot, snapshot != enforcement else { return self }
        var runtimes = wrappedRuntimes
        if permissionPolicy == .autonomous, snapshot != .off {
            runtimes.formUnion(Self.autonomousForcedWrapRuntimes)
        }
        return ExecutionSandboxSettings(
            enforcement: snapshot,
            wrappedRuntimes: runtimes,
            allowNetwork: snapshot == .off ? Self.defaultAllowNetwork : allowNetwork,
            failClosedRuntimes: Self.failClosedRuntimes(enforcement: snapshot, permissionPolicy: permissionPolicy)
        )
    }

    func enforcingSharedWorkspaceBoundary(
        required: Bool,
        runtime: AgentRuntimeID
    ) -> ExecutionSandboxSettings {
        guard required, enforcement != .off else { return self }
        var runtimes = wrappedRuntimes
        runtimes.insert(runtime)
        return ExecutionSandboxSettings(
            enforcement: .strict,
            wrappedRuntimes: runtimes,
            allowNetwork: allowNetwork,
            readScope: readScope
        )
    }

    /// Builds settings from persisted defaults.
    ///
    /// - Enforcement defaults to best-effort and remains independent from the
    ///   provider permission mode. An explicit Off is never silently changed.
    /// - Network is allowed by default (the CLI needs its model API); turning it
    ///   off produces an offline profile.
    /// - Self-sandboxing providers are only wrapped when the user opts in to
    ///   layering.
    static func current(
        permissionPolicy: PermissionPolicy,
        defaults: UserDefaults = .standard
    ) -> ExecutionSandboxSettings {
        resolve(permissionPolicy: permissionPolicy, defaults: defaults).effectiveSettings
    }

    static func resolve(
        permissionPolicy: PermissionPolicy,
        defaults: UserDefaults = .standard
    ) -> ExecutionSandboxResolution {
        resolve(
            permissionPolicy: permissionPolicy,
            storedEnforcement: ExecutionSandboxEnforcement.normalized(
                defaults.string(forKey: AppStorageKeys.sandboxEnforcement)
            ),
            storedAllowNetwork: defaults.object(forKey: AppStorageKeys.sandboxAllowNetwork) as? Bool,
            storedLayerNativeProviders: defaults.object(forKey: AppStorageKeys.sandboxLayerNativeProviders) as? Bool,
            storedReadScope: ExecutionSandboxReadScope.normalized(
                defaults.string(forKey: AppStorageKeys.sandboxReadScope)
            )
        )
    }

    static func resolve(
        permissionPolicy: PermissionPolicy,
        storedEnforcement: ExecutionSandboxEnforcement,
        storedAllowNetwork: Bool?,
        storedLayerNativeProviders: Bool?,
        storedReadScope: ExecutionSandboxReadScope
    ) -> ExecutionSandboxResolution {
        let enforcement = storedEnforcement
        // The "Allow Network In Sandbox" toggle is disabled (frozen at its last
        // value) in Settings whenever the STORED enforcement is Off. A stale
        // `false` left over from an earlier Offline session must not affect a
        // future run after enforcement is enabled again.
        let storedEnforcementWasOff = storedEnforcement == .off
        let resolutionReason: ExecutionSandboxResolutionReason? = nil

        // Network is allowed unless an explicit Bool `false` is stored AND that
        // toggle was actually reachable (stored enforcement wasn't Off). A
        // non-Bool / corrupt value also falls back to the default (network on)
        // — a deliberate fail-open so a damaged preference can't silently sever
        // the CLI's model API; the offline control is a user-set Bool toggle.
        let allowNetwork = storedEnforcementWasOff
            ? defaultAllowNetwork
            : (storedAllowNetwork ?? defaultAllowNetwork)
        let layerNative = storedLayerNativeProviders ?? defaultLayerNativeProviders
        var readScope = storedReadScope
        if enforcement == .strict {
            readScope = .enforce
        } else if enforcement == .off {
            readScope = .open
        }

        var wrappedRuntimes = defaultWrappedRuntimes
        if layerNative {
            wrappedRuntimes.formUnion(nativeSandboxRuntimes)
        }
        // In autonomous mode the self-sandboxing providers
        // (autonomousForcedWrapRuntimes) bypass their own confinement, so
        // ASTRA's wrap is their only remaining boundary — force it on for them
        // regardless of the layering toggle. Claude/Copilot are already in
        // defaultWrappedRuntimes.
        if permissionPolicy == .autonomous, enforcement != .off {
            wrappedRuntimes.formUnion(autonomousForcedWrapRuntimes)
        }

        return ExecutionSandboxResolution(
            storedEnforcement: storedEnforcement,
            effectiveSettings: ExecutionSandboxSettings(
                enforcement: enforcement,
                wrappedRuntimes: wrappedRuntimes,
                allowNetwork: allowNetwork,
                readScope: readScope,
                failClosedRuntimes: failClosedRuntimes(enforcement: enforcement, permissionPolicy: permissionPolicy)
            ),
            reason: resolutionReason
        )
    }

    private static func defaultReadScope(for enforcement: ExecutionSandboxEnforcement) -> ExecutionSandboxReadScope {
        switch enforcement {
        case .off:
            return .open
        case .bestEffort:
            return defaultReadScope
        case .strict:
            return .enforce
        }
    }
}

extension ExecutionSandboxResolution {
    func applyingAdmissionSnapshot(
        _ snapshot: ExecutionSandboxEnforcement?,
        permissionPolicy: PermissionPolicy
    ) -> ExecutionSandboxResolution {
        guard let snapshot else { return self }
        return ExecutionSandboxResolution(
            storedEnforcement: snapshot,
            effectiveSettings: effectiveSettings.applyingAdmissionSnapshot(
                snapshot,
                permissionPolicy: permissionPolicy
            ),
            reason: snapshot == storedEnforcement ? reason : nil
        )
    }

    func enforcingSharedWorkspaceBoundary(
        required: Bool,
        runtime: AgentRuntimeID
    ) -> ExecutionSandboxResolution {
        ExecutionSandboxResolution(
            storedEnforcement: storedEnforcement,
            effectiveSettings: effectiveSettings.enforcingSharedWorkspaceBoundary(
                required: required,
                runtime: runtime
            ),
            reason: reason
        )
    }
}

/// Outcome of a sandbox-wrapping decision. The caller (the process runner) owns
/// the side effects — auditing and turning `failClosed` into a process result —
/// while this type stays pure and testable.
enum ExecutionSandboxDecision: Equatable {
    /// Sandbox applied. `plan` is the rewritten launch plan whose executable is
    /// `sandbox-exec`. `writableRoots` is the canonical write allowlist (for
    /// auditing).
    case applied(plan: AgentRuntimeProcessLaunchPlan, writableRoots: [String])
    /// Sandbox intentionally not applied (disabled, runtime excluded,
    /// unsupported platform). Run the original plan unchanged.
    case skipped(reason: String)
    /// Sandbox wanted but could not be applied under best-effort. Run the
    /// original plan unchanged and surface a warning.
    case fallback(reason: String)
    /// Sandbox wanted but could not be applied under strict enforcement. The
    /// run must not proceed unconfined.
    case failClosed(reason: String)
}

struct ExecutionSandboxBoundaryReceipt: Equatable, Sendable {
    let writableRoots: [String]
    let writeDeniedRoots: [String]
    let readScope: ExecutionSandboxReadScope
    let readableRoots: [String]
    let readDeniedRoots: [String]
    let readAllowedRoots: [String]

    init(
        writableRoots: [String],
        writeDeniedRoots: [String],
        readScope: ExecutionSandboxReadScope = .open,
        readableRoots: [String] = [],
        readDeniedRoots: [String] = [],
        readAllowedRoots: [String] = []
    ) {
        self.writableRoots = writableRoots
        self.writeDeniedRoots = writeDeniedRoots
        self.readScope = readScope
        self.readableRoots = readableRoots
        self.readDeniedRoots = readDeniedRoots
        self.readAllowedRoots = readAllowedRoots
    }

    func explains(_ denial: RuntimeSandboxFileDenial) -> Bool {
        guard let path = ExecutionSandbox.canonicalize(denial.path) else { return false }
        switch denial.operation {
        case .read:
            if isWithin(path, roots: readDeniedRoots),
               !isWithin(path, roots: readAllowedRoots) {
                return true
            }
            return readScope == .enforce
                && !isWithin(path, roots: readableRoots + readAllowedRoots)
        case .write:
            if writeDeniedRoots.contains(where: { contains(path, root: $0) }) {
                return true
            }
            return !writableRoots.contains(where: { contains(path, root: $0) })
        case .access:
            return false
        }
    }

    private func isWithin(_ path: String, roots: [String]) -> Bool {
        roots.contains { contains(path, root: $0) }
    }

    private func contains(_ path: String, root: String) -> Bool {
        guard let canonicalRoot = ExecutionSandbox.canonicalize(root) else { return false }
        return path == canonicalRoot || path.hasPrefix(canonicalRoot + "/")
    }
}

/// Outcome of `ExecutionSandbox.decideForCommand`, the non-agent counterpart to
/// `ExecutionSandboxDecision` — a single CLI invocation (executable + args + cwd)
/// rather than a full `AgentRuntimeProcessLaunchPlan`.
enum ExecutionSandboxCommandDecision: Equatable {
    /// Sandbox applied. Run `executablePath`/`arguments` (now `sandbox-exec` plus
    /// the wrapped profile) instead of the original command.
    case applied(executablePath: String, arguments: [String], writableRoots: [String])
    /// Sandbox intentionally not applied (unsupported platform). Run the
    /// original command unchanged.
    case skipped(reason: String)
    /// Sandbox wanted but could not be applied under best-effort. Run the
    /// original command unchanged and surface a warning.
    case fallback(reason: String)
    /// Sandbox wanted but could not be applied under strict enforcement. The
    /// run must not proceed unconfined.
    case failClosed(reason: String)
}

/// Wraps provider CLI launches in a macOS Seatbelt profile. Best Effort keeps
/// the long-standing write boundary and can audit read-scope misses; Strict
/// additionally denies filesystem reads outside ASTRA's readable allowlist.
///
/// The single integration point is `decide(plan:providerHomeDirectory:settings:)`,
/// called from `AgentRuntimeProcessRunner` between launch-plan creation and
/// process construction. When wrapping applies, the returned plan's executable
/// becomes `/usr/bin/sandbox-exec` and the original executable + args are
/// appended after the profile and `-D` parameters.
///
/// Design notes (see docs/specs/2026-06-06-seatbelt-execution-sandbox-plan.md):
/// - Writable paths are passed as `sandbox-exec -D` parameters and referenced in
///   the profile via `(param "...")`, never string-interpolated, so a path
///   containing a quote/paren/space cannot break or escape the profile.
/// - Paths are canonicalized (tilde expanded, symlinks/firmlinks resolved to the
///   `/private` form the kernel matches against) before being trusted as roots.
/// - The write boundary is `(allow default)` + `(deny file-write*)` + scoped
///   re-allows. In Strict, the profile also denies `file-read*` and re-allows
///   only explicit workspace/input paths, provider state, temporary paths, and
///   system/toolchain roots. In Audit, a `debug deny file-read*` rule reports
///   would-deny reads without disabling the write boundary. Those reports land
///   only in the macOS unified system log (Console.app / `log stream`) — ASTRA
///   has no logging entitlement to read another process's sandbox denials and
///   does not capture or surface them; a developer must watch the system log
///   directly during dogfooding to see a strict-scope miss.
/// - Privacy-sensitive home/media/app roots are hard-denied even in Open/Audit
///   read scope so provider probes cannot trigger macOS TCC prompts under
///   ASTRA's name. A path inside those roots is re-allowed only when it is also
///   an explicit workspace/input/task root for the run.
enum ExecutionSandbox: Sendable {
    static let sandboxExecPath = "/usr/bin/sandbox-exec"

    /// System and toolchain roots providers commonly need to execute CLIs,
    /// dynamic libraries, developer tools, Homebrew installs, and shell support
    /// files. User data locations such as `/Applications`, `~/Pictures`, and
    /// `~/Music` are deliberately not included.
    static let defaultReadableSystemRoots: [String] = [
        "/System",
        "/bin",
        "/sbin",
        "/usr",
        "/usr/local",
        "/opt/homebrew",
        "/opt/local",
        "/Library/Frameworks",
        "/Library/Developer",
        "/Library/Apple",
        // Network-capable host CLIs (gcloud, ssh helpers, provider CLIs) consult
        // system DNS, proxy, and managed-preference state while resolving hosts.
        // These are system configuration roots, not user document locations.
        "/Library/Managed Preferences",
        "/Library/Preferences",
        "/Applications/Xcode.app",
        "/private/etc",
        // macOS resolves `/bin/sh` through this selector on some systems.
        // Shell-script CLIs such as `gcloud` can fail before their own code runs
        // if Seatbelt cannot read the selector symlink.
        "/private/var/select",
        // /var/run holds host runtime state — the mDNSResponder name-resolution
        // socket, other system daemon sockets, lock/pid files — that network-
        // capable provider CLIs reach (e.g. to resolve hostnames). Read-only
        // system state, not user data. Could be narrowed to the specific socket
        // paths (e.g. /var/run/mDNSResponder) once the exact need is pinned down.
        "/private/var/run",
        "/etc",
        "/dev"
    ]

    // MARK: - Developer toolchain

    /// The active developer directory (full Xcode or the standalone Command Line
    /// Tools), resolved the way Apple's tool shims (`/usr/bin/git`, `clang`, `make`)
    /// resolve it: an explicit `DEVELOPER_DIR`, then the `xcode-select` link, then
    /// the standalone CLT. Sandboxed providers run those shims constantly (e.g.
    /// `git` for repo context); if the profile can't read this directory the shim
    /// falls back to the system "install the command line developer tools" dialog
    /// even though the tools are installed — and when `xcode-select` points at
    /// `/Applications/Xcode.app`, the privacy deny on `/Applications` is exactly
    /// what blocks it. Resolved without spawning a process (cheap, side-effect free).
    static func activeDeveloperDirectory(
        environment: [String: String],
        fileManager: FileManager = .default
    ) -> String? {
        // 1. Respect an explicit, existing DEVELOPER_DIR — a deliberate override wins.
        if let explicit = environment["DEVELOPER_DIR"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !explicit.isEmpty, fileManager.fileExists(atPath: explicit) {
            return explicit
        }
        // 2. Prefer the standalone Command Line Tools. It lives in an already-readable,
        //    non-privacy-protected root (`/Library/Developer`) and — unlike full Xcode —
        //    needs no license acceptance, so the sandboxed git/clang shims just work
        //    without re-allowing `/Applications` or tripping the Xcode license gate.
        let commandLineTools = "/Library/Developer/CommandLineTools"
        if fileManager.fileExists(atPath: commandLineTools) {
            return commandLineTools
        }
        // 3. Fall back to whatever `xcode-select` points at (typically Xcode under
        //    `/Applications`), which the read-allow + protected re-allow below expose.
        if let linked = try? fileManager.destinationOfSymbolicLink(atPath: "/var/db/xcode_select_link"),
           linked.hasPrefix("/"), fileManager.fileExists(atPath: linked) {
            return linked
        }
        return nil
    }

    /// The directory the sandbox must grant read access to so Apple's tool shims can
    /// both *resolve* and *validate* the toolchain. A full Xcode shim stats the app
    /// bundle's `Info.plist`/`version.plist` (siblings of `Contents/Developer`), so
    /// the whole `.app` bundle is granted; the standalone Command Line Tools need
    /// only their own directory. Granting the read-only Xcode bundle is safe — it is
    /// system tooling, not user data, and already world-readable outside the sandbox.
    static func developerToolchainGrantRoot(_ developerDirectory: String) -> String {
        if let appRange = developerDirectory.range(of: ".app/", options: [.caseInsensitive]) {
            return String(developerDirectory[..<appRange.lowerBound]) + ".app"
        }
        return developerDirectory
    }

    /// The active developer toolchain as canonical sandbox path spellings, for the
    /// read allowlist and the protected-read re-allow. Empty when none resolves.
    static func developerDirectoryRoots(
        environment: [String: String],
        fileManager: FileManager = .default
    ) -> [String] {
        guard let directory = activeDeveloperDirectory(environment: environment, fileManager: fileManager),
              let canonical = canonicalize(developerToolchainGrantRoot(directory)) else { return [] }
        var seen: Set<String> = []
        return sandboxPathSpellings(canonical).filter { seen.insert($0).inserted }
    }

    /// `DEVELOPER_DIR` to pin into a wrapped provider's environment so toolchain
    /// shims resolve deterministically without reading `/var/db/xcode_select_link`
    /// (which the restricted read scope deliberately does not expose). Empty when
    /// none resolves or the plan already sets it (a deliberate value is respected).
    static func developerDirectoryEnvironment(
        plan: AgentRuntimeProcessLaunchPlan,
        fileManager: FileManager = .default
    ) -> [String: String] {
        if plan.environment["DEVELOPER_DIR"]?.isEmpty == false { return [:] }
        guard let directory = activeDeveloperDirectory(environment: plan.environment, fileManager: fileManager) else {
            return [:]
        }
        return ["DEVELOPER_DIR": directory]
    }

    /// `base` with the entries of `extra` not already present appended, order preserved.
    private static func appendingUnique(_ base: [String], _ extra: [String]) -> [String] {
        var seen = Set(base)
        return base + extra.filter { seen.insert($0).inserted }
    }

    // MARK: - Decision

    static func decide(
        plan: AgentRuntimeProcessLaunchPlan,
        providerHomeDirectory: String,
        additionalWritablePaths: [String] = [],
        additionalReadablePaths: [String]? = nil,
        workspaceWritable: Bool = true,
        settings: ExecutionSandboxSettings,
        fileManager: FileManager = .default
    ) -> ExecutionSandboxDecision {
        guard settings.enforcement != .off else {
            return .skipped(reason: "disabled")
        }
        guard settings.shouldWrap(runtime: plan.runtime) else {
            return .skipped(reason: "runtime_excluded")
        }

        let blocksWhenUnavailable = settings.enforcement == .strict
            || settings.failClosedRuntimes.contains(plan.runtime)
        let unavailable: (String) -> ExecutionSandboxDecision = { reason in
            blocksWhenUnavailable ? .failClosed(reason: reason) : .fallback(reason: reason)
        }

        guard let workspace = canonicalize(plan.currentDirectory), !workspace.isEmpty else {
            return unavailable("no_execution_path")
        }
        // A workspace that canonicalizes to `/` or a top-level system root would
        // make most of the filesystem writable — a no-op sandbox that still
        // reports "OS Sandboxed". Refuse to anchor on it (fail closed under
        // strict, fall back under best-effort) rather than ship a false boundary.
        guard !isOverlyBroadRoot(workspace) else {
            return unavailable("unsafe_execution_path")
        }
        guard fileManager.isExecutableFile(atPath: sandboxExecPath) else {
            return unavailable("sandbox_exec_missing")
        }

        let roots = writableRoots(
            plan: plan,
            providerHomeDirectory: providerHomeDirectory,
            additionalWritablePaths: additionalWritablePaths,
            canonicalWorkspace: workspace,
            includeWorkspace: workspaceWritable
        )
        // Defense-in-depth: `writableRoots` always seeds at least `/tmp`, so
        // this is currently unreachable — but it keeps the
        // invariant explicit (never wrap with an empty allowlist, which would
        // produce an all-writes-denied profile) if that derivation ever changes.
        guard !roots.isEmpty else {
            return unavailable("no_writable_roots")
        }

        let readAdditionalPaths = additionalReadablePaths ?? additionalWritablePaths
        let explicitReadRoots = explicitlyGrantedReadableRoots(
            plan: plan,
            additionalReadablePaths: readAdditionalPaths,
            canonicalWorkspace: workspace
        )
        // The active developer toolchain must stay readable wherever it lives, or
        // the providers' `git`/`clang` shims hit the system "install command line
        // developer tools" dialog. Folded into the read allowlist (so restricted
        // scope allows it regardless of location) and, below, into the protected
        // re-allow (so a toolchain under `/Applications` survives the privacy deny).
        let developerRoots = developerDirectoryRoots(environment: plan.environment, fileManager: fileManager)
        let readableRoots = settings.readScope == .open
            ? []
            : appendingUnique(
                readableRoots(
                    plan: plan,
                    providerHomeDirectory: providerHomeDirectory,
                    additionalReadablePaths: readAdditionalPaths,
                    canonicalWorkspace: workspace
                ),
                developerRoots
            )
        let readableMetadataRoots = settings.readScope == .open
            ? []
            : readableMetadataRoots(for: readableRoots)
        let protectedReadRoots = protectedReadRoots()
        let explicitProtectedReadAllowRoots = protectedReadAllowRoots(
            // Toolchain dirs under a protected root (Xcode at `/Applications/Xcode.app`)
            // are re-allowed in every scope; the filter drops toolchain dirs that
            // aren't under a protected root (e.g. the standalone CLT), which need no
            // re-allow.
            explicitReadRoots: explicitReadRoots + developerRoots,
            protectedReadRoots: protectedReadRoots
        )
        let protectedWriteDenyRoots = protectedWriteDenyRoots(
            paths: plan.sandboxProtectedWriteDenyPaths, writableRoots: roots
        )
        let protectedWriteAncestorDenyRoots = protectedWriteAncestorDenyRoots(
            paths: plan.sandboxProtectedWriteDenyPaths, writableRoots: roots
        )
        let hostControlBrokerSockets = hostControlBrokerSockets(plan: plan)
        let profile = makeProfile(
            writableRootCount: roots.count,
            readableRootCount: readableRoots.count,
            readableMetadataRootCount: readableMetadataRoots.count,
            protectedReadRootCount: protectedReadRoots.count,
            explicitProtectedReadAllowRootCount: explicitProtectedReadAllowRoots.count,
            protectedWriteDenyRootCount: protectedWriteDenyRoots.count,
            protectedWriteAncestorDenyRootCount: protectedWriteAncestorDenyRoots.count,
            reopenedWritableRoots: dockerClientRunFolders(in: roots),
            hostControlBrokerSocketCount: hostControlBrokerSockets.count,
            allowNetwork: settings.allowNetwork,
            readScope: settings.readScope
        )
        let arguments = makeArguments(
            profile: profile,
            writableRoots: roots,
            readableRoots: readableRoots,
            readableMetadataRoots: readableMetadataRoots,
            protectedReadRoots: protectedReadRoots,
            explicitProtectedReadAllowRoots: explicitProtectedReadAllowRoots,
            protectedWriteDenyRoots: protectedWriteDenyRoots,
            protectedWriteAncestorDenyRoots: protectedWriteAncestorDenyRoots,
            hostControlBrokerSockets: hostControlBrokerSockets,
            executablePath: plan.executablePath,
            arguments: plan.arguments
        )
        var wrapped = rewrite(
            plan,
            executablePath: sandboxExecPath,
            arguments: arguments,
            extraEnvironment: developerDirectoryEnvironment(plan: plan, fileManager: fileManager)
        )
        wrapped.executionSandboxBoundaryReceipt = ExecutionSandboxBoundaryReceipt(
            writableRoots: roots + ["/dev"],
            writeDeniedRoots: protectedWriteDenyRoots,
            readScope: settings.readScope,
            readableRoots: readableRoots + ["/dev"],
            readDeniedRoots: protectedReadRoots,
            readAllowedRoots: explicitProtectedReadAllowRoots
        )
        return .applied(plan: wrapped, writableRoots: roots)
    }

    // MARK: - Non-agent command wrapping

    /// Non-agent entry point: wraps a single CLI invocation (the task-validation
    /// harness — `pytest`/`npm test`/`swift test`/`xcodebuild`/`make test`, gated
    /// by `ValidationCommandPolicy` before ever reaching here) in the same
    /// write-scoped, privacy-root-denying Seatbelt profile `decide(...)` builds
    /// for agent runtimes, without requiring an `AgentRuntimeID` or a full
    /// `AgentRuntimeProcessLaunchPlan`.
    ///
    /// The persisted execution-sandbox setting remains authoritative here just
    /// as it does for provider launches. When enforcement is Off, validation
    /// runs unchanged rather than silently recreating a Seatbelt boundary.
    /// Read scope is always write-only (`.open` — broad reads, scoped writes):
    /// restricting reads for arbitrary project tooling is a much larger
    /// breakage surface than restricting writes, and the privacy-root deny
    /// (Photos/Music/Mail/Messages/`/Applications`/`/Volumes`/`/Network`) stays
    /// active regardless, exactly as it does for agent runs in Open scope.
    static func decideForCommand(
        executablePath: String,
        arguments: [String],
        currentDirectory: String,
        environment: [String: String],
        additionalWritablePaths: [String] = [],
        homeDirectory: String = NSHomeDirectory(),
        homeWritableRelativePaths: [String],
        settings: ExecutionSandboxSettings,
        fileManager: FileManager = .default
    ) -> ExecutionSandboxCommandDecision {
        guard settings.enforcement != .off else {
            return .skipped(reason: "sandbox_disabled")
        }
        let enforcement = settings.enforcement

        let unavailable: (String) -> ExecutionSandboxCommandDecision = { reason in
            enforcement == .strict ? .failClosed(reason: reason) : .fallback(reason: reason)
        }

        guard let workspace = canonicalize(currentDirectory), !workspace.isEmpty else {
            return unavailable("no_execution_path")
        }
        guard !isOverlyBroadRoot(workspace) else {
            return unavailable("unsafe_execution_path")
        }
        guard fileManager.isExecutableFile(atPath: sandboxExecPath) else {
            return unavailable("sandbox_exec_missing")
        }

        let roots = commandWritableRoots(
            canonicalWorkspace: workspace,
            additionalWritablePaths: additionalWritablePaths,
            homeDirectory: homeDirectory,
            homeWritableRelativePaths: homeWritableRelativePaths,
            environment: environment
        )
        guard !roots.isEmpty else {
            return unavailable("no_writable_roots")
        }

        // Read scope is always .open (see doc comment) — no readable-root
        // computation needed; only the always-on privacy-root deny applies.
        let explicitReadRoots = commandExplicitReadRoots(
            canonicalWorkspace: workspace,
            additionalWritablePaths: additionalWritablePaths
        )
        // The active developer toolchain must stay readable wherever it lives.
        // This matters even in .open scope: the privacy-root deny below denies
        // `/Applications` unconditionally (not gated by read scope), so on a
        // machine whose active DEVELOPER_DIR is full Xcode, a wrapped command
        // that invokes an Apple tool shim (`git`, `clang`, ...) would otherwise
        // hit the "install command line developer tools" dialog even though
        // the tools are installed — the exact bug already fixed once for the
        // agent path (see the design-note comment on `decide` above).
        let developerRoots = developerDirectoryRoots(environment: environment, fileManager: fileManager)
        let protectedReadRoots = protectedReadRoots()
        let explicitProtectedReadAllowRoots = protectedReadAllowRoots(
            explicitReadRoots: explicitReadRoots + developerRoots,
            protectedReadRoots: protectedReadRoots
        )
        let writeDenyRoots = protectedWriteDenyRoots(writableRoots: roots)
        let writeAncestorDenyRoots = protectedWriteAncestorDenyRoots(writableRoots: roots)
        let profile = makeProfile(
            writableRootCount: roots.count,
            protectedReadRootCount: protectedReadRoots.count,
            explicitProtectedReadAllowRootCount: explicitProtectedReadAllowRoots.count,
            protectedWriteDenyRootCount: writeDenyRoots.count,
            protectedWriteAncestorDenyRootCount: writeAncestorDenyRoots.count,
            allowNetwork: settings.allowNetwork,
            readScope: .open
        )
        let args = makeArguments(
            profile: profile,
            writableRoots: roots,
            protectedReadRoots: protectedReadRoots,
            explicitProtectedReadAllowRoots: explicitProtectedReadAllowRoots,
            protectedWriteDenyRoots: writeDenyRoots,
            protectedWriteAncestorDenyRoots: writeAncestorDenyRoots,
            executablePath: executablePath,
            arguments: arguments
        )
        return .applied(executablePath: sandboxExecPath, arguments: args, writableRoots: roots)
    }

    /// Writable roots for a non-agent command: the workspace, any additional
    /// paths, `$TMPDIR`/`/tmp`, and the given home-relative tool-cache paths
    /// resolved under `homeDirectory` — mirrors `writableRoots(plan:...)`'s
    /// dedup/filter tail without requiring an `AgentRuntimeProcessLaunchPlan`.
    private static func commandWritableRoots(
        canonicalWorkspace: String,
        additionalWritablePaths: [String],
        homeDirectory: String,
        homeWritableRelativePaths: [String],
        environment: [String: String]
    ) -> [String] {
        var raw: [String] = [canonicalWorkspace]
        raw.append(contentsOf: additionalWritablePaths)

        let trimmedHome = homeDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedHome.isEmpty, let canonicalHome = canonicalize(trimmedHome), !isOverlyBroadRoot(canonicalHome) {
            for relative in homeWritableRelativePaths {
                raw.append((trimmedHome as NSString).appendingPathComponent(relative))
            }
        }

        if let tmp = environment["TMPDIR"], !tmp.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            raw.append(tmp)
        }
        raw.append("/tmp")
        // The Darwin per-user CACHE directory (e.g. `/var/folders/<xx>/<hash>/C/`)
        // is a SIBLING of $TMPDIR (`.../T/`), not a subpath of it — granting
        // TMPDIR alone does not cover it. clang/swiftc write module-cache and
        // other build-tool scratch state to a `clang/` subdirectory there;
        // without granting it, a wrapped `swift build`/`swift test` fails with
        // "unable to open output file ... ModuleCache/...: Operation not
        // permitted" even with $TMPDIR granted. Confirmed by direct
        // reproduction, not inferred. Deliberately narrowed to the `clang`
        // subdirectory rather than the whole cache root: that root is a SHARED
        // namespace for every app's per-user cache on the machine (confirmed —
        // it contains dozens of unrelated apps' cache dirs, e.g. password
        // managers, browsers, editors), so granting all of it would let a
        // wrapped validation command read/write other applications' cached
        // state; only the compiler's own subdirectory is actually needed.
        if let cacheDir = darwinUserCacheDirectory() {
            raw.append((cacheDir as NSString).appendingPathComponent("clang"))
        }

        var seen: Set<String> = []
        return raw
            .compactMap { canonicalize($0) }
            .flatMap(sandboxPathSpellings)
            .filter { root in
                guard !isForbiddenWritableRoot(root) else { return false }
                return seen.insert(root).inserted
            }
    }

    /// The Darwin per-user cache directory via `confstr(_CS_DARWIN_USER_CACHE_DIR)`
    /// — the same mechanism `getconf DARWIN_USER_CACHE_DIR` uses. `nil` if the
    /// call fails (defensive; every observed macOS process has one).
    private static func darwinUserCacheDirectory() -> String? {
        var length = confstr(_CS_DARWIN_USER_CACHE_DIR, nil, 0)
        guard length > 0 else { return nil }
        var buffer = [Int8](repeating: 0, count: length)
        length = confstr(_CS_DARWIN_USER_CACHE_DIR, &buffer, buffer.count)
        guard length > 0, length <= buffer.count else { return nil }
        return String(cString: buffer)
    }

    /// Explicit read roots for the protected-root re-allow check — the
    /// workspace plus any additional writable paths, so a workspace nested
    /// under a protected root (e.g. kept under `~/Pictures/project`) isn't
    /// itself blocked by the always-on privacy deny.
    private static func commandExplicitReadRoots(
        canonicalWorkspace: String,
        additionalWritablePaths: [String]
    ) -> [String] {
        var seen: Set<String> = []
        return ([canonicalWorkspace] + additionalWritablePaths)
            .compactMap { canonicalize($0) }
            .flatMap(sandboxPathSpellings)
            .filter { root in
                guard !isForbiddenReadableRoot(root) else { return false }
                return seen.insert(root).inserted
            }
    }

    // MARK: - Safety guards

    /// Canonical roots too broad to anchor a write sandbox: granting any of
    /// these as the writable workspace subpath would make most of the
    /// filesystem writable, silently defeating the boundary. Compared against
    /// the already-canonicalized (`/private`-normalized) workspace path.
    static let overlyBroadRoots: Set<String> = [
        "/",
        "/private", "/private/var", "/private/tmp", "/private/etc",
        "/var", "/tmp", "/etc",
        "/usr", "/bin", "/sbin", "/opt", "/cores",
        "/System", "/Library", "/Applications",
        "/Users", "/Volumes", "/Network", "/dev"
    ]

    /// Whether `canonicalRoot` is too broad to safely anchor the write
    /// allowlist (the filesystem root or a well-known top-level system root).
    static func isOverlyBroadRoot(_ canonicalRoot: String) -> Bool {
        overlyBroadRoots.contains(canonicalRoot)
    }

    /// Canonical roots that must never enter the *writable allowlist*, no matter
    /// which source produced them (workspace, `directoriesToCreate`,
    /// `providerHomeDirectory`, `TMPDIR`). A misconfigured provider home or
    /// `TMPDIR` of `/` would otherwise emit `ROOT_N=/` and make the whole
    /// filesystem writable while still reporting the sandbox as applied.
    ///
    /// This is `overlyBroadRoots` minus the shared temp root: `/private/tmp`
    /// (canonical form of `/tmp`) is *intentionally* writable for every run, even
    /// though it is too broad to serve as the workspace anchor.
    static let forbiddenWritableRoots: Set<String> = overlyBroadRoots.subtracting(["/tmp", "/private/tmp"])

    /// Whether `canonicalRoot` is too broad to grant write access to.
    static func isForbiddenWritableRoot(_ canonicalRoot: String) -> Bool {
        forbiddenWritableRoots.contains(canonicalRoot)
    }

    /// Whether `canonicalRoot` is too broad to grant read access to under
    /// Strict. System/toolchain roots and `/private/tmp` are allowed, but broad
    /// user-data roots such as `/Users`, `/Applications`, and `/Library` are not.
    static func isForbiddenReadableRoot(_ canonicalRoot: String) -> Bool {
        if canonicalRoot == "/private/tmp" { return false }
        if canonicalReadableSystemRoots.contains(canonicalRoot) { return false }
        return overlyBroadRoots.contains(canonicalRoot)
    }

    /// Cheap, plan-free prediction of whether `decide(...)` would actually apply
    /// the sandbox for a run anchored on `workspacePath`. The preflight manifest
    /// uses this so the declared `osSandboxed` tier reflects reality —
    /// enforcement on, a usable non-broad workspace, and `sandbox-exec` present —
    /// rather than mere intent. It cannot see launch-time races (e.g.
    /// `sandbox-exec` removed between preflight and launch); those are audited at
    /// launch.
    static func willLikelyApply(
        workspacePath: String,
        settings: ExecutionSandboxSettings,
        fileManager: FileManager = .default
    ) -> Bool {
        guard settings.enforcement != .off else { return false }
        guard let workspace = canonicalize(workspacePath),
              !workspace.isEmpty,
              !isOverlyBroadRoot(workspace) else { return false }
        return fileManager.isExecutableFile(atPath: sandboxExecPath)
    }

    // MARK: - Writable roots

    static func writableRoots(
        plan: AgentRuntimeProcessLaunchPlan,
        providerHomeDirectory: String,
        additionalWritablePaths: [String] = [],
        canonicalWorkspace: String,
        includeWorkspace: Bool = true
    ) -> [String] {
        var raw: [String] = includeWorkspace ? [canonicalWorkspace] : []
        raw.append(contentsOf: plan.directoriesToCreate)
        // Exclusive workspaces can span multiple writable roots. Shared
        // workspaces omit their anchor and supply only the task output folder.
        // Read-only task inputs must never enter this write allow-list.
        raw.append(contentsOf: additionalWritablePaths)

        let trimmedHome = providerHomeDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedHome.isEmpty {
            raw.append(trimmedHome)
            if let canonicalHome = canonicalize(trimmedHome), !isOverlyBroadRoot(canonicalHome) {
                for relative in plan.sandboxHomeStateAccess.explicitHomeWritableRelativePaths {
                    raw.append((trimmedHome as NSString).appendingPathComponent(relative))
                }
            }
        } else if let envHome = plan.environment["HOME"]?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !envHome.isEmpty,
                  let canonicalHome = canonicalize(envHome),
                  !isOverlyBroadRoot(canonicalHome) {
            // If the provider runtime intentionally launches with a HOME, allow
            // only that provider's own state under it. Do not grant the HOME
            // root or generic shared cache/config roots from an inherited home.
            for relative in plan.sandboxHomeStateAccess.inheritedHomeWritableRelativePaths {
                raw.append((envHome as NSString).appendingPathComponent(relative))
            }
        }

        if let tmp = plan.environment["TMPDIR"], !tmp.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            raw.append(tmp)
        }
        raw.append("/tmp")

        // Drop any root that is too broad to grant write access to — regardless of
        // which source produced it — so a misconfigured provider home / TMPDIR / `/`
        // can never widen the allowlist to most of the filesystem. (`/private/tmp`
        // is deliberately retained; see `forbiddenWritableRoots`.)
        var seen: Set<String> = []
        return raw
            .compactMap { canonicalize($0) }
            .flatMap(sandboxPathSpellings)
            .filter { root in
                guard !isForbiddenWritableRoot(root) else { return false }
                return seen.insert(root).inserted
        }
    }

    static func readableRoots(
        plan: AgentRuntimeProcessLaunchPlan,
        providerHomeDirectory: String,
        additionalReadablePaths: [String] = [],
        canonicalWorkspace: String
    ) -> [String] {
        var raw: [String] = [canonicalWorkspace]
        raw.append(contentsOf: plan.directoriesToCreate)
        raw.append(contentsOf: plan.sandboxReadablePaths)
        raw.append(contentsOf: additionalReadablePaths)
        raw.append(contentsOf: providerStateRoots(plan: plan, providerHomeDirectory: providerHomeDirectory))

        if let executable = canonicalize(plan.executablePath) {
            raw.append((executable as NSString).deletingLastPathComponent)
        }
        if let shimDirectory = plan.browserShimDirectory?.trimmingCharacters(in: .whitespacesAndNewlines),
           !shimDirectory.isEmpty {
            raw.append(shimDirectory)
        }
        if let tmp = plan.environment["TMPDIR"], !tmp.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            raw.append(tmp)
        }
        raw.append("/tmp")
        raw.append(contentsOf: defaultReadableSystemRoots)

        var seen: Set<String> = []
        return raw
            .compactMap { canonicalize($0) }
            .flatMap(sandboxPathSpellings)
            .filter { root in
                guard !isForbiddenReadableRoot(root) else { return false }
                return seen.insert(root).inserted
        }
    }

    static func protectedReadRoots(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> [String] {
        var seen: Set<String> = []
        return PrivacySensitivePathPolicy.protectedDirectoryPaths(homeDirectory: homeDirectory)
            .compactMap { canonicalize($0) }
            .flatMap(sandboxPathSpellings)
            .filter { seen.insert($0).inserted }
    }

    static func explicitlyGrantedReadableRoots(
        plan: AgentRuntimeProcessLaunchPlan,
        additionalReadablePaths: [String] = [],
        canonicalWorkspace: String
    ) -> [String] {
        var raw: [String] = [canonicalWorkspace]
        raw.append(contentsOf: plan.directoriesToCreate)
        raw.append(contentsOf: plan.sandboxReadablePaths)
        raw.append(contentsOf: additionalReadablePaths)

        var seen: Set<String> = []
        return raw
            .compactMap { canonicalize($0) }
            .flatMap(sandboxPathSpellings)
            .filter { root in
                guard !isForbiddenReadableRoot(root) else { return false }
                return seen.insert(root).inserted
        }
    }

    static func protectedReadAllowRoots(
        explicitReadRoots: [String],
        protectedReadRoots: [String]
    ) -> [String] {
        var seen: Set<String> = []
        return explicitReadRoots
            .filter { explicitRoot in
                protectedReadRoots.contains { protectedRoot in
                    isSameOrDescendant(explicitRoot, of: protectedRoot)
                }
            }
            .filter { seen.insert($0).inserted }
    }

    static func readableMetadataRoots(for readableRoots: [String]) -> [String] {
        var seen: Set<String> = ["/"]
        var result: [String] = []
        for root in readableRoots {
            var current = root
            while current != "/" && !current.isEmpty {
                for spelling in sandboxPathSpellings(current) where seen.insert(spelling).inserted {
                    result.append(spelling)
                }
                let parent = (current as NSString).deletingLastPathComponent
                guard parent != current else { break }
                current = parent
            }
        }
        return result
    }

    /// Specific files to keep read-only even though they sit inside a writable
    /// root (e.g. injection-sensitive config under a shared provider home). Only
    /// paths that actually fall under a granted writable root are emitted — a
    /// deny for a path nothing can write would be a no-op.
    ///
    /// The folders ASTRA keeps for tasks outside their own (`TaskHostFolders`)
    /// are always among them, whatever the caller asked for, and no grant opens
    /// them: also not one that lies inside, but for `dockerClientRunFolders`. For
    /// `paths` such a grant wins, as when a workspace is in a read-only input.
    static func protectedWriteDenyRoots(paths: [String] = [], writableRoots: [String]) -> [String] {
        let asked = paths.compactMap { canonicalize($0) }
            .filter { path in writableRoots.contains { isSameOrDescendant(path, of: $0) } }
        let hostFolders = TaskHostFolders.protectedRoots.compactMap { canonicalize($0) }
            .filter { path in
                writableRoots.contains { isSameOrDescendant(path, of: $0) || isSameOrDescendant($0, of: path) }
            }
        var seen: Set<String> = []
        return (asked + hostFolders)
            .flatMap(sandboxPathSpellings)
            .filter { seen.insert($0).inserted }
    }

    /// Which of `writableRoots` are the Docker folder of a run. A run gets one
    /// only when it starts Docker itself, and it stays writable inside the
    /// denied folder of all tasks.
    static func dockerClientRunFolders(in writableRoots: [String]) -> [Int] {
        let folders = canonicalize(TaskDockerClientDirectory.currentRoot.path).map(sandboxPathSpellings) ?? []
        return writableRoots.indices.filter { index in
            folders.contains { TaskDockerClientDirectory.isRunFolder(writableRoots[index], root: $0) }
        }
    }

    /// Literal ancestors whose rename/unlink must be denied so a provider cannot
    /// move a protected input to a new spelling and then mutate it outside the
    /// path-based deny above. These rules intentionally do not deny writes to
    /// descendants; ordinary workspace files beside the input remain writable.
    static func protectedWriteAncestorDenyRoots(paths: [String] = [], writableRoots: [String]) -> [String] {
        var seen: Set<String> = []
        var ancestors: [String] = []
        for rawPath in paths + TaskHostFolders.protectedRoots {
            guard let protectedPath = canonicalize(rawPath) else { continue }
            var current = (protectedPath as NSString).deletingLastPathComponent
            while current != "/", !current.isEmpty {
                guard writableRoots.contains(where: { isSameOrDescendant(current, of: $0) }) else {
                    break
                }
                for spelling in sandboxPathSpellings(current) where seen.insert(spelling).inserted {
                    ancestors.append(spelling)
                }
                let parent = (current as NSString).deletingLastPathComponent
                guard parent != current else { break }
                current = parent
            }
            // If the grant's own requested path is itself a symlink (its
            // standardized spelling differs from its canonicalized target),
            // canonicalizing it above loses that entry: the deny/subpath rules
            // this function's sibling `protectedWriteDenyRoots` emits only cover
            // the resolved target, so the symlink's own directory entry — when
            // it sits under a writable root — is otherwise free to be unlinked
            // or renamed without ever touching the target's protected content.
            // Deny unlink of that exact entry (not its ancestors, which the
            // walk above already covers via the canonical target's chain).
            //
            // The "under a writable root" check must use the CANONICAL form of
            // the symlink's own parent directory — `writableRoots` is populated
            // in canonical (e.g. `/private/tmp/...`) spelling throughout this
            // file, so comparing it against the uncanonicalized standardized
            // path (`/tmp/...`) would silently never match. The deny rule itself
            // must still target the symlink's own (unresolved) path spellings,
            // or the rule would just re-deny the already-covered target.
            let standardizedRaw = WorkspacePathPresentation.standardizedPath(rawPath)
            guard standardizedRaw != protectedPath,
                  let canonicalParent = canonicalize((standardizedRaw as NSString).deletingLastPathComponent),
                  writableRoots.contains(where: { isSameOrDescendant(canonicalParent, of: $0) }) else {
                continue
            }
            for spelling in sandboxPathSpellings(standardizedRaw) where seen.insert(spelling).inserted {
                ancestors.append(spelling)
            }
        }
        return ancestors
    }

    private static func providerStateRoots(
        plan: AgentRuntimeProcessLaunchPlan,
        providerHomeDirectory: String
    ) -> [String] {
        let trimmedHome = providerHomeDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
        let home: String
        let relativePaths: [String]
        if !trimmedHome.isEmpty {
            home = trimmedHome
            relativePaths = plan.sandboxHomeStateAccess.explicitHomeWritableRelativePaths
        } else if let envHome = plan.environment["HOME"]?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !envHome.isEmpty {
            home = envHome
            relativePaths = plan.sandboxHomeStateAccess.inheritedHomeWritableRelativePaths
        } else {
            return []
        }
        guard !home.isEmpty,
              let canonicalHome = canonicalize(home),
              !isOverlyBroadRoot(canonicalHome) else {
            return []
        }
        return relativePaths.map { relative in
            (home as NSString).appendingPathComponent(relative)
        }
    }

    private static var canonicalReadableSystemRoots: Set<String> {
        Set(defaultReadableSystemRoots.compactMap(canonicalize))
    }

    private static func isSameOrDescendant(_ path: String, of root: String) -> Bool {
        path == root || path.hasPrefix(root + "/")
    }

    /// The HOME ASTRA can safely reason about for provider-owned state. A caller
    /// must pass an explicit provider home or set HOME in the launch plan; ASTRA
    /// never falls back to its own process home for sandbox grants.
    static func effectiveHome(plan: AgentRuntimeProcessLaunchPlan, providerHomeDirectory: String) -> String {
        if !providerHomeDirectory.isEmpty {
            return providerHomeDirectory
        }
        if let envHome = plan.environment["HOME"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !envHome.isEmpty {
            return envHome
        }
        return ""
    }

    // MARK: - Profile generation

    /// Generates the Seatbelt profile. Writable roots are referenced positionally
    /// as `(param "ROOT_<i>")` so the actual paths are supplied out-of-band via
    /// `sandbox-exec -D` and never interpolated into this text.
    static func makeProfile(
        writableRootCount: Int,
        readableRootCount: Int = 0,
        readableMetadataRootCount: Int = 0,
        protectedReadRootCount: Int = 0,
        explicitProtectedReadAllowRootCount: Int = 0,
        protectedWriteDenyRootCount: Int = 0,
        protectedWriteAncestorDenyRootCount: Int = 0,
        reopenedWritableRoots: [Int] = [],
        hostControlBrokerSocketCount: Int = 0,
        allowNetwork: Bool,
        readScope: ExecutionSandboxReadScope = .open
    ) -> String {
        var lines: [String] = [
            "(version 1)",
            "(allow default)"
        ]
        switch readScope {
        case .open:
            break
        case .audit:
            lines.append("(debug deny file-read*)")
            lines.append(contentsOf: readAllowBlock(
                readableRootCount: readableRootCount,
                readableMetadataRootCount: readableMetadataRootCount
            ))
        case .enforce:
            lines.append("(deny file-read*)")
            lines.append(contentsOf: readAllowBlock(
                readableRootCount: readableRootCount,
                readableMetadataRootCount: readableMetadataRootCount
            ))
        }
        lines.append(contentsOf: protectedReadDenyBlock(protectedReadRootCount: protectedReadRootCount))
        lines.append(contentsOf: explicitProtectedReadAllowBlock(
            explicitProtectedReadAllowRootCount: explicitProtectedReadAllowRootCount
        ))
        if !allowNetwork {
            lines.append("(deny network*)")
        }
        for index in 0..<hostControlBrokerSocketCount {
            lines.append(
                "(allow network-outbound (literal (param \"\(hostControlBrokerSocketParameterName(index))\")))"
            )
        }
        // Deny all writes, then re-allow the scoped roots. Last match wins in
        // SBPL, so the scoped allow below overrides this blanket deny.
        lines.append("(deny file-write*)")

        var allow: [String] = ["(allow file-write*"]
        for index in 0..<writableRootCount {
            allow.append("    (subpath (param \"\(rootParameterName(index))\"))")
        }
        // Device nodes (ptys, /dev/null, etc.) — provider-spawned shells need
        // these and they are not user data.
        allow.append("    (subpath \"/dev\"))")
        lines.append(contentsOf: allow)
        // Carve protected files or directories back out of the writable allow
        // above. Last match wins in SBPL, so this deny overrides the broad
        // write-allow for both the root itself and every descendant.
        lines.append(contentsOf: protectedWriteDenyBlock(protectedWriteDenyRootCount: protectedWriteDenyRootCount))
        for index in reopenedWritableRoots {
            lines.append("(allow file-write* (subpath (param \"\(rootParameterName(index))\")))")
        }
        lines.append(contentsOf: protectedWriteAncestorDenyBlock(
            protectedWriteAncestorDenyRootCount: protectedWriteAncestorDenyRootCount
        ))

        return lines.joined(separator: "\n") + "\n"
    }

    private static func protectedWriteDenyBlock(protectedWriteDenyRootCount: Int) -> [String] {
        guard protectedWriteDenyRootCount > 0 else { return [] }
        var deny: [String] = ["(deny file-write*"]
        for index in 0..<protectedWriteDenyRootCount {
            deny.append("    (literal (param \"\(protectedWriteDenyRootParameterName(index))\"))")
            deny.append("    (subpath (param \"\(protectedWriteDenyRootParameterName(index))\"))")
        }
        deny.append(")")
        return deny
    }

    private static func protectedWriteAncestorDenyBlock(
        protectedWriteAncestorDenyRootCount: Int
    ) -> [String] {
        guard protectedWriteAncestorDenyRootCount > 0 else { return [] }
        var deny: [String] = ["(deny file-write-unlink"]
        for index in 0..<protectedWriteAncestorDenyRootCount {
            deny.append("    (literal (param \"\(protectedWriteAncestorDenyRootParameterName(index))\"))")
        }
        deny.append(")")
        return deny
    }

    private static func readAllowBlock(
        readableRootCount: Int,
        readableMetadataRootCount: Int
    ) -> [String] {
        var lines: [String] = ["(allow file-read*"]
        lines.append("    (literal \"/\")")
        for index in 0..<readableRootCount {
            lines.append("    (subpath (param \"\(readRootParameterName(index))\"))")
        }
        lines.append("    (subpath \"/dev\"))")
        // Ancestor directories of readable roots get METADATA-ONLY access: the
        // kernel can stat/resolve a path through them, but the sandboxed process
        // cannot list their contents (readdir). This lets a deep auth root like
        // ~/.copilot be reached without granting a readable listing of ~ or
        // /Users. file-read* on the roots themselves (above) still allows the
        // actual reads.
        if readableMetadataRootCount > 0 {
            lines.append("(allow file-read-metadata")
            for index in 0..<readableMetadataRootCount {
                lines.append("    (literal (param \"\(readMetadataRootParameterName(index))\"))")
            }
            lines.append(")")
        }
        return lines
    }

    private static func protectedReadDenyBlock(protectedReadRootCount: Int) -> [String] {
        guard protectedReadRootCount > 0 else { return [] }
        var deny: [String] = ["(deny file-read*"]
        for index in 0..<protectedReadRootCount {
            deny.append("    (subpath (param \"\(protectedReadRootParameterName(index))\"))")
        }
        deny.append(")")
        return deny
    }

    private static func explicitProtectedReadAllowBlock(
        explicitProtectedReadAllowRootCount: Int
    ) -> [String] {
        guard explicitProtectedReadAllowRootCount > 0 else { return [] }
        var allow: [String] = ["(allow file-read*"]
        for index in 0..<explicitProtectedReadAllowRootCount {
            allow.append("    (subpath (param \"\(explicitProtectedReadAllowRootParameterName(index))\"))")
        }
        allow.append(")")
        return allow
    }

    static func rootParameterName(_ index: Int) -> String {
        "ROOT_\(index)"
    }

    static func readRootParameterName(_ index: Int) -> String {
        "READ_ROOT_\(index)"
    }

    static func protectedReadRootParameterName(_ index: Int) -> String {
        "PROTECTED_READ_ROOT_\(index)"
    }

    static func explicitProtectedReadAllowRootParameterName(_ index: Int) -> String {
        "EXPLICIT_PROTECTED_READ_ALLOW_ROOT_\(index)"
    }

    static func readMetadataRootParameterName(_ index: Int) -> String {
        "READ_LITERAL_ROOT_\(index)"
    }

    static func protectedWriteDenyRootParameterName(_ index: Int) -> String {
        "PROTECTED_WRITE_DENY_ROOT_\(index)"
    }

    static func protectedWriteAncestorDenyRootParameterName(_ index: Int) -> String {
        "PROTECTED_WRITE_ANCESTOR_DENY_ROOT_\(index)"
    }

    static func hostControlBrokerSocketParameterName(_ index: Int) -> String {
        "HOST_CONTROL_BROKER_SOCKET_\(index)"
    }

    private static func hostControlBrokerSockets(
        plan: AgentRuntimeProcessLaunchPlan
    ) -> [String] {
        guard let rawPath = plan.environment[HostControlBrokerIPC.endpointEnvironmentKey],
              let validatedPath = try? HostControlBrokerIPC.validatedSocketPath(rawPath),
              let canonicalPath = canonicalize(validatedPath) else {
            return []
        }
        return [canonicalPath]
    }

    /// Assembles the full `sandbox-exec` argument vector:
    /// `-p <profile> -D ROOT_0=<path> -D READ_ROOT_0=<path> ... <realExecutable> <realArgs...>`.
    static func makeArguments(
        profile: String,
        writableRoots: [String],
        readableRoots: [String] = [],
        readableMetadataRoots: [String] = [],
        protectedReadRoots: [String] = [],
        explicitProtectedReadAllowRoots: [String] = [],
        protectedWriteDenyRoots: [String] = [],
        protectedWriteAncestorDenyRoots: [String] = [],
        hostControlBrokerSockets: [String] = [],
        executablePath: String,
        arguments: [String]
    ) -> [String] {
        var result: [String] = ["-p", profile]
        for (index, root) in writableRoots.enumerated() {
            result.append("-D")
            result.append("\(rootParameterName(index))=\(root)")
        }
        for (index, root) in readableRoots.enumerated() {
            result.append("-D")
            result.append("\(readRootParameterName(index))=\(root)")
        }
        for (index, root) in readableMetadataRoots.enumerated() {
            result.append("-D")
            result.append("\(readMetadataRootParameterName(index))=\(root)")
        }
        for (index, root) in protectedReadRoots.enumerated() {
            result.append("-D")
            result.append("\(protectedReadRootParameterName(index))=\(root)")
        }
        for (index, root) in explicitProtectedReadAllowRoots.enumerated() {
            result.append("-D")
            result.append("\(explicitProtectedReadAllowRootParameterName(index))=\(root)")
        }
        for (index, root) in protectedWriteDenyRoots.enumerated() {
            result.append("-D")
            result.append("\(protectedWriteDenyRootParameterName(index))=\(root)")
        }
        for (index, root) in protectedWriteAncestorDenyRoots.enumerated() {
            result.append("-D")
            result.append("\(protectedWriteAncestorDenyRootParameterName(index))=\(root)")
        }
        for (index, path) in hostControlBrokerSockets.enumerated() {
            result.append("-D")
            result.append("\(hostControlBrokerSocketParameterName(index))=\(path)")
        }
        result.append(canonicalize(executablePath) ?? executablePath)
        result.append(contentsOf: arguments)
        return result
    }

    // MARK: - Path canonicalization

    /// Expands `~`, resolves symlinks, and normalizes macOS firmlinks
    /// (`/var`, `/tmp`, `/etc`) to the `/private` form the sandbox kernel matches
    /// against. Returns `nil` for empty input.
    static func canonicalize(_ rawPath: String) -> String? {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        // An interior newline is never a legitimate path and would be dangerous
        // as a sandbox parameter value — reject rather than canonicalize it.
        guard trimmed.rangeOfCharacter(from: .newlines) == nil else { return nil }

        let expanded = (trimmed as NSString).expandingTildeInPath
        var resolved = (expanded as NSString).resolvingSymlinksInPath

        // A relative path cannot anchor a kernel subpath rule; reject it instead
        // of passing a meaningless `-D` value that would silently confine nothing.
        guard resolved.hasPrefix("/") else { return nil }

        // `resolvingSymlinksInPath` may strip a leading `/private`, but the
        // kernel evaluates the `/private`-prefixed real path. Re-add it for the
        // known firmlinks so subpath matching lines up.
        for firmlink in ["/var", "/tmp", "/etc"] where resolved == firmlink || resolved.hasPrefix(firmlink + "/") {
            resolved = "/private" + resolved
            break
        }
        return resolved
    }

    /// Seatbelt usually matches the `/private/...` real path, but script exec and
    /// a few system shims can report firmlink spellings such as `/var/...`.
    /// Keep both forms for already-approved roots without widening to their
    /// parent directories.
    private static func sandboxPathSpellings(_ canonicalPath: String) -> [String] {
        var result = [canonicalPath]
        let aliases = [
            (canonical: "/private/var", visible: "/var"),
            (canonical: "/private/tmp", visible: "/tmp"),
            (canonical: "/private/etc", visible: "/etc")
        ]
        for alias in aliases {
            if canonicalPath == alias.canonical {
                result.append(alias.visible)
            } else if canonicalPath.hasPrefix(alias.canonical + "/") {
                result.append(alias.visible + String(canonicalPath.dropFirst(alias.canonical.count)))
            }
        }
        return result
    }

    // MARK: - Plan rewriting

    private static func rewrite(
        _ plan: AgentRuntimeProcessLaunchPlan,
        executablePath: String,
        arguments: [String],
        extraEnvironment: [String: String] = [:]
    ) -> AgentRuntimeProcessLaunchPlan {
        AgentRuntimeProcessLaunchPlan(
            runtime: plan.runtime,
            executablePath: executablePath,
            arguments: arguments,
            currentDirectory: plan.currentDirectory,
            // Merge keeps any value the plan already set (a deliberate DEVELOPER_DIR
            // wins over the resolved one).
            environment: extraEnvironment.isEmpty
                ? plan.environment
                : plan.environment.merging(extraEnvironment) { current, _ in current },
            browserShimDirectory: plan.browserShimDirectory,
            providerVersion: plan.providerVersion,
            parsesJSONLines: plan.parsesJSONLines,
            directoriesToCreate: plan.directoriesToCreate,
            sandboxReadablePaths: plan.sandboxReadablePaths,
            sandboxHomeStateAccess: plan.sandboxHomeStateAccess,
            sandboxProtectedWriteDenyPaths: plan.sandboxProtectedWriteDenyPaths,
            providerDetectedFields: plan.providerDetectedFields,
            commandPlannedFields: plan.commandPlannedFields,
            interactiveAsk: plan.interactiveAsk,
            pathMapper: plan.pathMapper,
            executionEnvironment: plan.executionEnvironment,
            sharedConfigurationHostURL: plan.sharedConfigurationHostURL
        )
    }
}
