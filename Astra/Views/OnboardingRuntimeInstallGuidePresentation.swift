import Foundation
import ASTRACore

/// One runtime the first-run guide offers when this Mac has no AI runtime.
struct OnboardingRuntimeInstallGuideEntry: Equatable, Identifiable {
    let id: AgentRuntimeID
    let title: String
    /// Who makes it and how you sign in, in plain words.
    let detail: String
    /// The vendor's Terminal install command; nil means "use the page".
    let command: String?
    let installPageURL: URL?
}

struct OnboardingRuntimeInstallGuideStep: Equatable, Identifiable {
    let number: Int
    let text: String
    /// The step carries the Open Terminal button.
    let opensTerminal: Bool

    var id: Int { number }
}

/// Pure projection for the Runtime step when no AI runtime is installed:
/// a plain-language explanation, three numbered steps, one recommended
/// runtime first and the rest behind "More runtimes". `RuntimeSetupModel`
/// owns the probes and `RuntimeRemediationCatalog` owns the commands; this
/// type only decides what the step shows, so a test can pin it.
enum OnboardingRuntimeInstallGuidePresentation {
    static let heading = "Install an AI runtime"
    static let subtitle = "ASTRA needs an AI runtime to do the work: a command-line tool from an AI company, "
        + "such as Claude Code or GitHub Copilot CLI, that you sign in to with your own account. "
        + "ASTRA didn't find one on this Mac."

    static let steps: [OnboardingRuntimeInstallGuideStep] = [
        OnboardingRuntimeInstallGuideStep(
            number: 1,
            text: "Open Terminal, the Mac app for typing commands.",
            opensTerminal: true
        ),
        OnboardingRuntimeInstallGuideStep(
            number: 2,
            text: "Copy an install command below, paste it into Terminal, and press Return.",
            opensTerminal: false
        ),
        OnboardingRuntimeInstallGuideStep(
            number: 3,
            text: "Come back here. ASTRA finds the runtime and helps you sign in.",
            opensTerminal: false
        )
    ]

    static let openTerminalTitle = "Open Terminal"
    static let copyTitle = "Copy"
    static let copiedTitle = "Copied"
    static let installPageTitle = "Install page"
    static let pageOnlyNote = "Follow the steps on the install page."
    static let recheckPrompt = "Installed one?"
    static let recheckTitle = "Check again"
    static let checkingTitle = "Checking…"
    static let continueRequirement = "Install a runtime, then choose Check again."

    /// True only once a full check has run and found no runtime binary at
    /// all. A runtime that is installed but signed out, slow to answer, or
    /// refused by the health-check policy still has a binary, so the normal
    /// chooser (with its Sign in / Use actions) stays.
    static func showsGuide(
        runtimes: [AgentRuntimeID],
        statuses: [AgentRuntimeID: HealthStatus],
        hasCompletedInitialRefresh: Bool
    ) -> Bool {
        guard hasCompletedInitialRefresh, !runtimes.isEmpty else { return false }
        return runtimes.allSatisfy { statuses[$0] == .missingBinary }
    }

    /// Recommended runtimes first, then the ones with a copyable command,
    /// then page-only ones; registry order breaks ties. The first entry is
    /// the recommendation shown open; `more(_:)` is everything after it.
    static func entries(for runtimes: [AgentRuntimeID]) -> [OnboardingRuntimeInstallGuideEntry] {
        let ordered = runtimes.enumerated().sorted { lhs, rhs in
            let lhsKey = sortKey(lhs.element, registryIndex: lhs.offset)
            let rhsKey = sortKey(rhs.element, registryIndex: rhs.offset)
            return lhsKey.lexicographicallyPrecedes(rhsKey)
        }
        return ordered.enumerated().map { position, element in
            entry(for: element.element, isRecommended: position == 0)
        }
    }

    static func recommended(
        _ entries: [OnboardingRuntimeInstallGuideEntry]
    ) -> OnboardingRuntimeInstallGuideEntry? {
        entries.first
    }

    static func more(
        _ entries: [OnboardingRuntimeInstallGuideEntry]
    ) -> [OnboardingRuntimeInstallGuideEntry] {
        Array(entries.dropFirst())
    }

    static func moreTitle(count: Int) -> String {
        "More runtimes (\(count))"
    }

    static func copyButtonTitle(for runtime: AgentRuntimeID, lastCopied: AgentRuntimeID?) -> String {
        runtime == lastCopied ? copiedTitle : copyTitle
    }

    static func copyAccessibilityLabel(
        for entry: OnboardingRuntimeInstallGuideEntry,
        lastCopied: AgentRuntimeID?
    ) -> String {
        entry.id == lastCopied
            ? "\(entry.title) install command copied"
            : "Copy the \(entry.title) install command"
    }

    private static func entry(
        for runtime: AgentRuntimeID,
        isRecommended: Bool
    ) -> OnboardingRuntimeInstallGuideEntry {
        let install = RuntimeRemediationCatalog.manualInstall(for: runtime)
        let parts = (isRecommended ? ["Recommended"] : []) + detailParts(for: runtime)
        return OnboardingRuntimeInstallGuideEntry(
            id: runtime,
            title: runtime.displayName,
            detail: capitalizedFirstLetter(parts.joined(separator: " · ")),
            command: install.command,
            installPageURL: install.pageURL
        )
    }

    private static func sortKey(_ runtime: AgentRuntimeID, registryIndex: Int) -> [Int] {
        let recommendedRank = RuntimeProviderListPresentation.recommendedOrder.firstIndex(of: runtime) ?? Int.max
        let pageOnlyRank = RuntimeRemediationCatalog.manualInstall(for: runtime).command == nil ? 1 : 0
        return [recommendedRank, pageOnlyRank, registryIndex]
    }

    private static func detailParts(for runtime: AgentRuntimeID) -> [String] {
        switch runtime {
        case .claudeCode: ["by Anthropic", "sign in with a Claude account"]
        case .copilotCLI: ["by GitHub", "sign in with a GitHub account"]
        case .codexCLI: ["by OpenAI", "sign in with ChatGPT or an API key"]
        case .antigravityCLI: ["by Google", "sign in with a Google account"]
        case .cursorCLI: ["by Cursor", "sign in with a Cursor account"]
        case .openCodeCLI: ["open source", "uses an API key from your AI provider"]
        default: []
        }
    }

    private static func capitalizedFirstLetter(_ text: String) -> String {
        guard let first = text.first else { return text }
        return first.uppercased() + text.dropFirst()
    }
}
