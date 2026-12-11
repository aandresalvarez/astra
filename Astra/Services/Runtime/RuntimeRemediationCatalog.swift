import Foundation
import ASTRACore

/// How ASTRA can get a missing runtime installed.
enum RuntimeInstallRemediation: Equatable {
    /// The adapter publishes a managed install plan (npm/brew) that
    /// `RuntimeCLIInstaller` can run in-app. Whether a plan actually
    /// resolves still depends on the package manager being present —
    /// callers must fall back to `installURL` when `plan(for:)` is nil.
    case managed
    /// No safe in-app installer exists (the vendor only ships an
    /// interactive or curl|bash installer). Open the official page.
    case linkOnly(URL?)
}

/// How a sign-in launched by ASTRA gets verified afterwards.
enum RuntimeAuthVerification: Equatable {
    /// Re-run a read-only status command until it reports an
    /// authenticated session. `binary` overrides which executable is
    /// probed (nil = the runtime's own binary).
    case probe(binary: String?, args: [String], semantic: RuntimeAuthProbeSemantic)
    /// The provider has no safe local status probe; the account is
    /// validated when the first task starts.
    case deferredToTaskStart(note: String)
    /// Only a manual re-check makes sense — the cheapest reliable probe
    /// is expensive (e.g. Antigravity's live model call).
    case manualRecheck(note: String)
}

enum RuntimeAuthProbeSemantic: Equatable {
    /// Output must pass `RuntimeReadinessDiagnostics.showsAuthenticatedSession`.
    case authenticatedSession
    /// Output must list at least one credential (OpenCode `auth list`).
    case configuredCredentials
    /// Exit 0 with non-empty stdout is enough (gcloud ADC token).
    case nonEmptyStdout
}

struct RuntimeAuthRemediation: Equatable {
    /// Full command handed to Terminal, shell-quoted centrally.
    let terminalCommand: String
    /// Copyable command shown in the UI. Kept free of env exports so it
    /// reads like the vendor's documented login command.
    let displayCommand: String
    /// Extra step the login needs beyond running the command.
    let instruction: String?
    let verification: RuntimeAuthVerification

    /// The command to hand to Terminal for a runtime ASTRA found at
    /// `executablePath`: `terminalCommand` with its leading binary replaced
    /// by that path, shell-quoted, when the binary is the runtime's own.
    /// Detection searches folders such as `~/.local/bin`, where the vendors'
    /// native installers put the CLI, but a new Terminal window may not
    /// have that folder on its PATH yet, and the bare name would fail with
    /// "command not found". Commands for another tool (`gh`, `gcloud`), and
    /// an empty or relative path, keep `terminalCommand` as written.
    func launchCommand(executablePath: String) -> String {
        let path = executablePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard path.hasPrefix("/") else { return terminalCommand }
        let words = terminalCommand.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: false)
        guard let binary = words.first,
              String(binary) == (path as NSString).lastPathComponent else {
            return terminalCommand
        }
        let arguments = words.count > 1 ? " " + words[1] : ""
        return RuntimeRemediationCatalog.shellQuoted(path) + arguments
    }
}

struct RuntimeRemediation: Equatable {
    let install: RuntimeInstallRemediation
    let auth: RuntimeAuthRemediation
}

/// What a person runs themselves to install a runtime: the vendor's
/// documented Terminal command and the page it comes from.
struct RuntimeManualInstall: Equatable {
    /// Nil when the vendor's current installer would leave a binary that
    /// runtime detection does not find; the page is still offered.
    let command: String?
    let pageURL: URL?
}

/// Single machine-readable source for "what fixes this runtime": which
/// install path exists and which login command + verification probe to
/// use. The onboarding wizard's buttons render from this table instead of
/// prose hints, so every non-ready runtime has a functional action.
enum RuntimeRemediationCatalog {
    static func remediation(
        for runtime: AgentRuntimeID,
        claudeProvider: ClaudeProvider = .anthropic
    ) -> RuntimeRemediation {
        switch runtime {
        case .claudeCode:
            return RuntimeRemediation(install: .managed, auth: claudeAuth(provider: claudeProvider))
        case .copilotCLI:
            return RuntimeRemediation(
                install: .managed,
                auth: RuntimeAuthRemediation(
                    terminalCommand: "copilot",
                    displayCommand: "copilot",
                    instruction: "Type /login when Copilot opens, then quit it. ASTRA uses the same Copilot state as Terminal for authentication while keeping task cache and logs scoped to ASTRA.",
                    verification: .deferredToTaskStart(
                        note: "Copilot confirms the account when your first task starts."
                    )
                )
            )
        case .antigravityCLI:
            return RuntimeRemediation(
                install: .linkOnly(installURL(for: runtime)),
                auth: RuntimeAuthRemediation(
                    terminalCommand: "agy",
                    displayCommand: "agy",
                    instruction: "Complete Google Sign-In in your browser, then return to ASTRA and use Verify.",
                    verification: .manualRecheck(
                        note: "Verifying Antigravity runs a short live check, so ASTRA only does it on demand."
                    )
                )
            )
        case .codexCLI:
            return RuntimeRemediation(
                install: .managed,
                auth: RuntimeAuthRemediation(
                    terminalCommand: "codex login",
                    displayCommand: "codex login",
                    instruction: "A browser window opens to finish the sign-in.",
                    verification: .probe(binary: nil, args: ["login", "status"], semantic: .authenticatedSession)
                )
            )
        case .cursorCLI:
            return RuntimeRemediation(
                install: .linkOnly(installURL(for: runtime)),
                auth: RuntimeAuthRemediation(
                    terminalCommand: "cursor-agent login",
                    displayCommand: "cursor-agent login",
                    instruction: "A browser window opens to finish the sign-in.",
                    verification: .probe(binary: nil, args: ["status"], semantic: .authenticatedSession)
                )
            )
        case .openCodeCLI:
            return RuntimeRemediation(
                install: .managed,
                auth: RuntimeAuthRemediation(
                    terminalCommand: "opencode auth login",
                    displayCommand: "opencode auth login",
                    instruction: "Pick your provider and paste an API key in Terminal.",
                    verification: .probe(binary: nil, args: ["auth", "list"], semantic: .configuredCredentials)
                )
            )
        default:
            // Future runtimes fall back to the descriptor's prose hints:
            // no managed install, login command from the docs page.
            return RuntimeRemediation(
                install: .linkOnly(installURL(for: runtime)),
                auth: RuntimeAuthRemediation(
                    terminalCommand: AgentRuntimeAdapterRegistry.descriptor(for: runtime).executableName,
                    displayCommand: AgentRuntimeAdapterRegistry.descriptor(for: runtime).executableName,
                    instruction: AgentRuntimeAdapterRegistry.descriptor(for: runtime).authHint,
                    verification: .manualRecheck(note: "Re-check after signing in.")
                )
            )
        }
    }

    /// `gh auth login` flow for the optional GitHub capability — same
    /// machinery as the runtimes, so the wizard's GitHub line can offer a
    /// working sign-in too.
    static var githubAuth: RuntimeAuthRemediation {
        RuntimeAuthRemediation(
            terminalCommand: "gh auth login",
            displayCommand: "gh auth login",
            instruction: nil,
            verification: .probe(
                binary: "gh",
                args: ["auth", "status", "--hostname", "github.com"],
                semantic: .authenticatedSession
            )
        )
    }

    static func installURL(for runtime: AgentRuntimeID) -> URL? {
        AgentRuntimeAdapterRegistry.descriptor(for: runtime).prerequisite.installURL
    }

    /// The install command the first-run guide shows when no runtime is
    /// installed. Each command is copied verbatim from the vendor's install
    /// page, needs neither Homebrew nor npm, and puts the binary in
    /// `~/.local/bin`, a folder runtime detection always searches, so
    /// "Check again" finds it without a new login shell.
    static func manualInstall(for runtime: AgentRuntimeID) -> RuntimeManualInstall {
        switch runtime {
        case .claudeCode:
            // code.claude.com/docs/en/setup, "Native Install (Recommended)".
            return RuntimeManualInstall(
                command: "curl -fsSL https://claude.ai/install.sh | bash",
                pageURL: installURL(for: runtime)
            )
        case .copilotCLI:
            // The descriptor's page is GitHub's product page, which lists no
            // command; the docs page below documents this install script.
            return RuntimeManualInstall(
                command: "curl -fsSL https://gh.io/copilot-install | bash",
                pageURL: URL(string: "https://docs.github.com/en/copilot/how-tos/set-up/install-copilot-cli")
            )
        case .codexCLI:
            // The Codex CLI docs and github.com/openai/codex: standalone installer.
            return RuntimeManualInstall(
                command: "curl -fsSL https://chatgpt.com/codex/install.sh | sh",
                pageURL: installURL(for: runtime)
            )
        case .antigravityCLI:
            // antigravity.google/docs/cli-getting-started, macOS installer.
            return RuntimeManualInstall(
                command: "curl -fsSL https://antigravity.google/cli/install.sh | bash",
                pageURL: installURL(for: runtime)
            )
        default:
            // Cursor's install page now installs a CLI other than
            // `cursor-agent`, and OpenCode's installer writes to
            // ~/.opencode/bin, which detection does not search. A copied
            // command would end in "still not found", so offer the page.
            return RuntimeManualInstall(command: nil, pageURL: installURL(for: runtime))
        }
    }

    /// POSIX single-quote escaping: wraps in single quotes and escapes
    /// embedded single quotes as `'\''`. Used for every value ASTRA
    /// interpolates into a Terminal command (paths can contain spaces —
    /// "Application Support" — or quotes).
    static func shellQuoted(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static func claudeAuth(provider: ClaudeProvider) -> RuntimeAuthRemediation {
        switch provider {
        case .anthropic:
            return RuntimeAuthRemediation(
                terminalCommand: "claude /login",
                displayCommand: "claude /login",
                instruction: "You can also set ANTHROPIC_API_KEY instead of signing in.",
                verification: .probe(binary: nil, args: ["auth", "status"], semantic: .authenticatedSession)
            )
        case .vertex:
            return RuntimeAuthRemediation(
                terminalCommand: "gcloud auth application-default login",
                displayCommand: "gcloud auth application-default login",
                instruction: "Claude routes through Vertex AI, so sign-in happens via Google Cloud ADC.",
                verification: .probe(
                    binary: "gcloud",
                    args: ["auth", "application-default", "print-access-token", "--quiet"],
                    semantic: .nonEmptyStdout
                )
            )
        }
    }
}
