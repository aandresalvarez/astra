import Foundation

/// Product-level classification of a CLI's state, derived from running
/// `which` + a liveness probe + an optional semantic check against stdout.
///
/// Cases, in rough "pain" order:
///   - `healthy`       — binary resolves, liveness probe exits 0, and any
///                       semantic check passed. User can run the skill.
///   - `unverified`    — the CLI is usable but not proven: no contextual
///                       target was available to prove target-specific access,
///                       or a slow-start CLI gave no answer within its budget.
///   - `unauthenticated` — binary resolves and runs but a semantic probe
///                       (e.g. `gcloud auth list`) says no active identity.
///                       User needs to log in; the app can link to the fix.
///   - `authorizationRequired` — the identity is valid, but an external
///                       policy requires an explicit user authorization.
///   - `unresponsive`  — binary resolves but the liveness probe timed out
///                       or exited non-zero. Often means broken install or
///                       hung background state.
///   - `missingBinary` — `which` / PATH scan returned nothing. User needs
///                       to install it.
///   - `notChecked`    — the declared check is not a read-only status
///                       command (`HealthCheckPolicy`), so it was never run.
///                       Not usable: an unrun check is not a pass.
public enum HealthStatus: Sendable, Equatable {
    case healthy(path: String, version: String)
    case unverified(path: String, detail: String)
    case unauthenticated(detail: String)
    case authorizationRequired(detail: String, authorizationURL: URL?)
    case unresponsive(detail: String)
    case missingBinary
    case notChecked(detail: String)

    /// The declared check was refused and never ran: neither a pass nor a
    /// failure a sign-in or install could fix.
    public var isNotChecked: Bool {
        if case .notChecked = self { return true }
        return false
    }

    public var executablePath: String? {
        switch self {
        case .healthy(let path, _), .unverified(let path, _):
            return path
        case .unauthenticated, .authorizationRequired, .unresponsive, .missingBinary, .notChecked:
            return nil
        }
    }

    /// Whether the prerequisite can be used without blocking launch. An
    /// unverified contextual target remains usable, but must not be described
    /// as target access having been proved.
    public var isUsable: Bool {
        switch self {
        case .healthy, .unverified:
            return true
        case .unauthenticated, .authorizationRequired, .unresponsive, .missingBinary, .notChecked:
            return false
        }
    }
}

/// A semantic check inspects liveness stdout/stderr and returns whether the
/// binary is in a "good" state *beyond* simply exiting 0. Typical use:
/// `gcloud auth list --format=value(account)` exits 0 even when the user
/// has no active account — the output is just empty. Semantic checks catch
/// that.
///
/// Encoded as an enum (not a closure) so it can be stored in `Codable`
/// prerequisite specs. The checker resolves the enum to behaviour.
public enum SemanticCheck: String, Codable, Sendable, Equatable {
    /// Pass iff stdout, trimmed, is non-empty. Used for `gcloud auth list`
    /// and similar "lists the active principal" probes.
    case stdoutNonEmpty
    /// Pass iff stderr does NOT contain "Cannot connect" — catches
    /// `docker ps` when the daemon is off (binary is installed but the
    /// user still can't use it).
    case stderrNoDaemonError
}

/// Runs `which <binary>` then a liveness probe. Translates the runner's
/// `RunResult` into a `HealthStatus` a view / install wizard can show.
///
/// Design notes:
///   - We deliberately prefer `/usr/bin/env which` over a PATH-scan to
///     match the user's actual shell lookup behaviour (respects user
///     aliases via env, doesn't care whether `which` is a builtin).
///   - `/usr/bin/env` itself is guaranteed to exist on macOS. If it
///     doesn't, the machine is broken at a level we can't recover from.
///   - Liveness timeout default is short (3s). A binary that can't answer
///     `--version` in 3s is effectively unresponsive for interactive use.
///     A prerequisite with a `slowStartTimeout` gets that budget instead.
public struct EnvironmentHealthChecker: Sendable {
    /// What a liveness probe that gets no answer within its timeout means.
    public enum TimeoutOutcome: Sendable, Equatable {
        /// No answer is a failure: `.unresponsive`.
        case unresponsive
        /// No answer leaves the resolved binary usable but unproven:
        /// `.unverified`. For CLIs whose cold start can outlast any
        /// reasonable budget while they are installed and signed in.
        case unverified
    }

    public static let defaultEnvPath = "/usr/bin/env"
    public static let defaultLivenessTimeout: TimeInterval = 3
    public static var defaultFallbackDirectories: [String] {
        [
            "\(NSHomeDirectory())/.local/bin",
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "\(NSHomeDirectory())/.npm-global/bin",
            "\(NSHomeDirectory())/.astra/tools",
            "/usr/bin"
        ]
    }

    private let runner: BinaryRunner
    private let envPath: String
    /// Explicit PATH to pass to `which`. Nil = inherit. Tests inject this.
    private let overridePath: String?
    /// The environment both probe steps run with, read once per check. Nil =
    /// inherit ASTRA's own. A CLI that is a script finds its interpreter on
    /// this `PATH`, so it must be the one a task's run gets: opened from
    /// Finder, the Dock or by Sparkle, ASTRA itself has launchd's
    /// `/usr/bin:/bin:/usr/sbin:/sbin`, where `gcloud` finds only macOS's
    /// Python 3.9 and refuses to load. The app passes its run environment
    /// (`EnvironmentHealthChecker.runEnvironment`).
    private let probeEnvironment: @Sendable () -> [String: String]?
    private let fallbackDirectories: [String]
    private let isExecutable: @Sendable (String) -> Bool
    private let isInstalled: @Sendable (String) -> Bool

    public init(
        runner: BinaryRunner = ProcessBinaryRunner(),
        envPath: String = EnvironmentHealthChecker.defaultEnvPath,
        overridePath: String? = nil,
        probeEnvironment: @escaping @Sendable () -> [String: String]? = { nil },
        fallbackDirectories: [String] = EnvironmentHealthChecker.defaultFallbackDirectories,
        isExecutable: @escaping @Sendable (String) -> Bool = {
            FileManager.default.isExecutableFile(atPath: $0)
        },
        isInstalled: @escaping @Sendable (String) -> Bool = { TrustedExecutablePath.isInstalled($0) }
    ) {
        self.runner = runner
        self.envPath = envPath
        self.overridePath = overridePath
        self.probeEnvironment = probeEnvironment
        self.fallbackDirectories = fallbackDirectories
        self.isExecutable = isExecutable
        self.isInstalled = isInstalled
    }

    /// Check a prerequisite with the probe it declares. A prerequisite with a
    /// `slowStartTimeout` gets that budget, and comes back `.unverified` —
    /// never `.unresponsive` — when its probe still gets no answer.
    public func check(_ prerequisite: CLIPrerequisite) async -> HealthStatus {
        guard prerequisite.hasValidSlowStartTimeout else {
            return .notChecked(detail: "Invalid slow-start timeout; use a finite value from 3 to 60 seconds.")
        }
        return await check(
            binary: prerequisite.binary,
            livenessArgs: prerequisite.livenessArgs,
            semantic: prerequisite.semantic,
            timeout: prerequisite.slowStartTimeout ?? Self.defaultLivenessTimeout,
            onTimeout: prerequisite.slowStartTimeout == nil ? .unresponsive : .unverified
        )
    }

    /// Check a single binary. Order: resolve → liveness → semantic.
    /// Any failure short-circuits and maps to the most specific status.
    public func check(
        binary: String,
        livenessArgs: [String] = ["--version"],
        semantic: SemanticCheck? = nil,
        timeout: TimeInterval = EnvironmentHealthChecker.defaultLivenessTimeout,
        onTimeout: TimeoutOutcome = .unresponsive
    ) async -> HealthStatus {
        guard timeout.isFinite, timeout > 0, timeout <= CLIPrerequisite.slowStartTimeoutRange.upperBound else {
            return .notChecked(detail: "Invalid probe timeout; use a positive, finite value no greater than 60 seconds.")
        }
        // Step 1: resolve path via `env which <binary>`.
        let environment = probeEnvironment()
        let whichEnv: [String: String]? = overridePath.map { ["PATH": $0] } ?? environment
        let whichResult = await runner.run(
            path: envPath,
            args: ["which", binary],
            timeout: timeout,
            environment: whichEnv
        )

        let whichPath = whichResult.isSuccess
            ? whichResult.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            : ""
        let resolved = whichPath.isEmpty
            ? fallbackExecutablePath(binary: binary)
            : whichPath
        guard !resolved.isEmpty else {
            return .missingBinary
        }

        // A check with no arguments only finds the binary; it never runs it.
        if HealthCheckPolicy.isExistenceOnly(binary: binary, arguments: livenessArgs) {
            return binary.contains("/") || resolved.hasPrefix("/")
                ? .healthy(path: resolved, version: "")
                : .notChecked(detail: "not checked: `\(resolved)` is not an absolute path")
        }
        // A check that is not a read-only status command is never run: it
        // would run on every scan, unasked (`HealthCheckPolicy`).
        guard HealthCheckPolicy.isReadOnly(binary: binary, arguments: livenessArgs) else {
            return .notChecked(detail: HealthCheckPolicy.refusal(binary: binary, arguments: livenessArgs))
        }
        // And what was found must be that CLI: a declared path still an
        // installed path once symlinks resolve, a bare name found on ASTRA's
        // own search path as an absolute path (`TrustedExecutablePath`).
        guard binary.contains("/") ? isInstalled(resolved) : resolved.hasPrefix("/") else {
            return .notChecked(detail: "not checked: `\(resolved)` is not an installed copy of \((binary as NSString).lastPathComponent)")
        }

        // Step 2: liveness probe. Run the resolved binary directly so we're
        // not dependent on PATH for the second hop; the binary itself still
        // reads PATH for its interpreter.
        let liveness = await runner.run(
            path: resolved,
            args: livenessArgs,
            timeout: timeout,
            environment: environment
        )

        switch liveness.outcome {
        case .launchFailed(let reason):
            // `which` returned a path, but we couldn't exec it. Rare, but
            // possible with broken symlinks or permission changes.
            return .unresponsive(detail: reason)
        case .timedOut:
            switch onTimeout {
            case .unresponsive:
                return .unresponsive(detail: "timed out after \(Int(timeout))s")
            case .unverified:
                // The semantic check needs output it never got, so a timed-out
                // auth probe proves nothing either way: not signed out.
                return .unverified(
                    path: resolved,
                    detail: "No answer within \(Int(timeout))s; not verified"
                )
            }
        case .cancelled:
            return .unresponsive(detail: "cancelled")
        case .exited(let code) where code != 0:
            if let detail = GCloudCredentialProbe.authenticationFailure(
                binary: binary, arguments: livenessArgs, stderr: liveness.stderr
            ) {
                return .unauthenticated(detail: detail)
            }
            let tail = liveness.stderr.isEmpty ? liveness.stdout : liveness.stderr
            return .unresponsive(detail: "exit \(code): \(tail.trimmed(max: 120))")
        case .exited:
            break  // clean exit, fall through to semantic check
        }

        let version = liveness.stdout
            .split(separator: "\n", maxSplits: 1)
            .first
            .map(String.init)?
            .trimmingCharacters(in: .whitespaces)
            ?? ""

        // Step 3: optional semantic check.
        if let semantic {
            if !semantic.passes(stdout: liveness.stdout, stderr: liveness.stderr) {
                return .unauthenticated(
                    detail: semantic.failureDetail(stdout: liveness.stdout, stderr: liveness.stderr)
                )
            }
        }

        return .healthy(path: resolved, version: version)
    }

    private func fallbackExecutablePath(binary: String) -> String {
        for directory in fallbackDirectories {
            let path = URL(fileURLWithPath: directory)
                .appendingPathComponent(binary)
                .path
            if isExecutable(path) {
                return path
            }
        }
        return ""
    }
}

// MARK: - SemanticCheck interpretation

public extension SemanticCheck {
    func passes(stdout: String, stderr: String) -> Bool {
        switch self {
        case .stdoutNonEmpty:
            return !stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .stderrNoDaemonError:
            let lowered = stderr.lowercased()
            return !(lowered.contains("cannot connect")
                || lowered.contains("daemon is not running")
                || lowered.contains("is the docker daemon running"))
        }
    }

    func failureDetail(stdout: String, stderr: String) -> String {
        switch self {
        case .stdoutNonEmpty:
            return "no active account"
        case .stderrNoDaemonError:
            return "daemon unreachable"
        }
    }
}

// MARK: - String convenience

private extension String {
    func trimmed(max: Int) -> String {
        let oneLine = replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespaces)
        if oneLine.count <= max { return oneLine }
        return String(oneLine.prefix(max - 1)) + "…"
    }
}
