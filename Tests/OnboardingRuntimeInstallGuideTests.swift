import AppKit
import Foundation
import SwiftUI
import Testing
@testable import ASTRA
import ASTRACore

// MARK: - Presentation

@Suite("Onboarding runtime install guide presentation")
struct OnboardingRuntimeInstallGuidePresentationTests {
    private typealias Guide = OnboardingRuntimeInstallGuidePresentation
    private let runtimes: [AgentRuntimeID] = [.claudeCode, .copilotCLI, .codexCLI]

    @Test("The guide waits for a full check, then shows only when no runtime binary exists")
    func guideShowsOnlyWhenNothingIsInstalled() {
        let allMissing = Dictionary(uniqueKeysWithValues: runtimes.map { ($0, HealthStatus.missingBinary) })

        #expect(!Guide.showsGuide(runtimes: runtimes, statuses: allMissing, hasCompletedInitialRefresh: false))
        #expect(Guide.showsGuide(runtimes: runtimes, statuses: allMissing, hasCompletedInitialRefresh: true))
        #expect(!Guide.showsGuide(runtimes: [], statuses: [:], hasCompletedInitialRefresh: true))

        // A binary that exists in any state keeps the chooser and its actions.
        let installedStates: [HealthStatus] = [
            .healthy(path: "/bin/claude", version: "1.0"),
            .unverified(path: "/bin/claude", detail: "slow"),
            .unauthenticated(detail: "signed out"),
            .authorizationRequired(detail: "approve", authorizationURL: nil),
            .unresponsive(detail: "timed out"),
            .notChecked(detail: "refused")
        ]
        for state in installedStates {
            var statuses = allMissing
            statuses[.codexCLI] = state
            #expect(
                !Guide.showsGuide(runtimes: runtimes, statuses: statuses, hasCompletedInitialRefresh: true),
                "\(state) still means a runtime binary was found"
            )
        }

        // A runtime that was never checked is not proof that nothing is installed.
        var unchecked = allMissing
        unchecked[.copilotCLI] = nil
        #expect(!Guide.showsGuide(runtimes: runtimes, statuses: unchecked, hasCompletedInitialRefresh: true))
    }

    @Test("One recommended runtime leads; the rest sit behind More, page-only ones last")
    func oneRecommendedRuntimeLeads() throws {
        let entries = Guide.entries(for: AgentRuntimeAdapterRegistry.runtimeIDs)
        let recommended = try #require(Guide.recommended(entries))
        let more = Guide.more(entries)

        #expect(recommended.id == .claudeCode)
        #expect(recommended.detail == "Recommended · by Anthropic · sign in with a Claude account")
        #expect(recommended.command == "curl -fsSL https://claude.ai/install.sh | bash")
        #expect(more.count == AgentRuntimeAdapterRegistry.runtimeIDs.count - 1)
        #expect(Guide.moreTitle(count: more.count) == "More runtimes (\(more.count))")
        #expect(more.first?.id == .copilotCLI)
        #expect(more.allSatisfy { !$0.detail.hasPrefix("Recommended") })

        let firstPageOnly = try #require(more.firstIndex { $0.command == nil })
        #expect(more[firstPageOnly...].allSatisfy { $0.command == nil }, "page-only runtimes come after every runtime with a command")
        #expect(Set(more[firstPageOnly...].map(\.id)) == [.cursorCLI, .openCodeCLI])
    }

    @Test("Every runtime gets a plain description and an official install page")
    func everyRuntimeHasDescriptionAndPage() {
        for entry in Guide.entries(for: AgentRuntimeAdapterRegistry.runtimeIDs) {
            #expect(!entry.detail.isEmpty, "\(entry.id.rawValue) needs a plain description")
            #expect(entry.detail.first?.isUppercase == true)
            #expect(entry.installPageURL?.scheme == "https", "\(entry.id.rawValue) needs an https install page")
            #expect(entry.title == entry.id.displayName)
        }
    }

    @Test("Steps say what to do in plain words, starting with Terminal")
    func stepsArePlainAndStartWithTerminal() {
        #expect(Guide.steps.map(\.number) == [1, 2, 3])
        #expect(Guide.steps.filter(\.opensTerminal).map(\.number) == [1])
        #expect(Guide.steps[1].text == "Copy an install command below, paste it into Terminal, and press Return.")
        #expect(Guide.heading == "Install an AI runtime")
        #expect(Guide.subtitle.contains("AI runtime"))
        #expect(Guide.subtitle.contains("didn't find one on this Mac"))
        #expect(Guide.continueRequirement == "Install a runtime, then choose Check again.")
        #expect(Guide.recheckTitle == "Check again")
    }

    @Test("Copy reads Copied only for the runtime copied last")
    func copyFeedbackFollowsLastCopiedRuntime() throws {
        let entry = try #require(Guide.entries(for: [.claudeCode, .codexCLI]).first)

        #expect(Guide.copyButtonTitle(for: .claudeCode, lastCopied: nil) == "Copy")
        #expect(Guide.copyButtonTitle(for: .claudeCode, lastCopied: .claudeCode) == "Copied")
        #expect(Guide.copyButtonTitle(for: .codexCLI, lastCopied: .claudeCode) == "Copy")
        #expect(Guide.copyAccessibilityLabel(for: entry, lastCopied: nil) == "Copy the Claude Code install command")
        #expect(Guide.copyAccessibilityLabel(for: entry, lastCopied: .claudeCode) == "Claude Code install command copied")
    }

    @Test("First-run setup offers Quit, and says setup comes back")
    func firstRunOffersQuit() {
        #expect(OnboardingPresentationPolicy.quitActionTitle == "Quit ASTRA")
        #expect(OnboardingPresentationPolicy.quitActionHelp.contains("Setup opens again"))
    }
}

// MARK: - Catalog

@Suite("Runtime manual install commands")
struct RuntimeManualInstallCatalogTests {
    @Test("Commands are the vendors' documented installers, copied verbatim")
    func commandsMatchVendorDocs() {
        let expected: [AgentRuntimeID: String] = [
            .claudeCode: "curl -fsSL https://claude.ai/install.sh | bash",
            .copilotCLI: "curl -fsSL https://gh.io/copilot-install | bash",
            .codexCLI: "curl -fsSL https://chatgpt.com/codex/install.sh | sh",
            .antigravityCLI: "curl -fsSL https://antigravity.google/cli/install.sh | bash"
        ]
        for runtime in AgentRuntimeAdapterRegistry.runtimeIDs {
            #expect(
                RuntimeRemediationCatalog.manualInstall(for: runtime).command == expected[runtime],
                "\(runtime.rawValue) install command changed; re-check the vendor's install page"
            )
        }
    }

    @Test("Commands fetch only from the vendor over https and never escalate")
    func commandsStayOnVendorHosts() throws {
        let vendorHosts: [AgentRuntimeID: String] = [
            .claudeCode: "claude.ai",
            .copilotCLI: "gh.io",
            .codexCLI: "chatgpt.com",
            .antigravityCLI: "antigravity.google"
        ]
        for runtime in AgentRuntimeAdapterRegistry.runtimeIDs {
            guard let command = RuntimeRemediationCatalog.manualInstall(for: runtime).command else { continue }
            let host = try #require(vendorHosts[runtime], "\(runtime.rawValue) has a command but no vetted host")
            #expect(command.hasPrefix("curl -fsSL https://\(host)/"))
            #expect(!command.contains("sudo"))
            #expect(!command.contains("http://"))
        }
    }

    @Test("Runtimes whose installer ASTRA cannot detect get the page, not a command")
    func undetectableInstallersArePageOnly() {
        for runtime in [AgentRuntimeID.cursorCLI, .openCodeCLI] {
            let install = RuntimeRemediationCatalog.manualInstall(for: runtime)
            #expect(install.command == nil)
            #expect(install.pageURL == RuntimeRemediationCatalog.installURL(for: runtime))
        }
        // GitHub's product page has no command; the guide links the docs page.
        #expect(
            RuntimeRemediationCatalog.manualInstall(for: .copilotCLI).pageURL?.absoluteString
                == "https://docs.github.com/en/copilot/how-tos/set-up/install-copilot-cli"
        )
    }
}

@Suite("Runtime sign-in launch command")
struct RuntimeSignInLaunchCommandTests {
    private let claude = RuntimeRemediationCatalog.remediation(for: .claudeCode).auth

    @Test("A found runtime signs in through its own path, quoted")
    func usesTheFoundPath() {
        #expect(claude.launchCommand(executablePath: "/Users/test/.local/bin/claude") == "'/Users/test/.local/bin/claude' /login")
        #expect(claude.launchCommand(executablePath: "/Users/o'neil/App Support/claude") == "'/Users/o'\\''neil/App Support/claude' /login")
        let copilot = RuntimeRemediationCatalog.remediation(for: .copilotCLI).auth
        #expect(copilot.launchCommand(executablePath: "/Users/test/.local/bin/copilot") == "'/Users/test/.local/bin/copilot'")
    }

    @Test("Another tool's command, or no usable path, keeps the command as written")
    func keepsCommandOtherwise() {
        #expect(claude.launchCommand(executablePath: "") == "claude /login")
        #expect(claude.launchCommand(executablePath: "claude") == "claude /login")
        #expect(claude.launchCommand(executablePath: "/opt/tools/claude-wrapper") == "claude /login")
        let gh = RuntimeAuthRemediation(
            terminalCommand: "gh auth login",
            displayCommand: "gh auth login",
            instruction: nil,
            verification: .manualRecheck(note: "")
        )
        #expect(gh.launchCommand(executablePath: "/Users/test/.local/bin/copilot") == "gh auth login")
    }
}

// MARK: - Model

private final class StatusBox: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: HealthStatus]
    private var calls = 0

    init(_ values: [String: HealthStatus]) {
        self.values = values
    }

    func status(for binary: String) -> HealthStatus {
        lock.lock(); defer { lock.unlock() }
        calls += 1
        return values[binary] ?? .missingBinary
    }

    func set(_ binary: String, _ status: HealthStatus) {
        lock.lock(); defer { lock.unlock() }
        values[binary] = status
    }

    var probeCount: Int {
        lock.lock(); defer { lock.unlock() }
        return calls
    }
}

private final class RecordingLauncher: TerminalCommandLaunching, @unchecked Sendable {
    private let lock = NSLock()
    private var _launched: [String] = []
    private var _opened = 0

    var launched: [String] {
        lock.lock(); defer { lock.unlock() }
        return _launched
    }

    var opened: Int {
        lock.lock(); defer { lock.unlock() }
        return _opened
    }

    func launchInTerminal(command: String) throws {
        lock.lock(); defer { lock.unlock() }
        _launched.append(command)
    }

    func openTerminalApp() {
        lock.lock(); defer { lock.unlock() }
        _opened += 1
    }
}

private final class PasteboardRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var _strings: [String] = []

    var strings: [String] {
        lock.lock(); defer { lock.unlock() }
        return _strings
    }

    func append(_ string: String) {
        lock.lock(); defer { lock.unlock() }
        _strings.append(string)
    }
}

private let guideRuntimes: [AgentRuntimeID] = [.claudeCode, .copilotCLI, .codexCLI]

@MainActor
private func makeGuideModel(
    statuses: StatusBox,
    launcher: RecordingLauncher = RecordingLauncher(),
    pasteboard: PasteboardRecorder = PasteboardRecorder()
) -> RuntimeSetupModel {
    let defaults = InMemoryDefaults()
    var authRunner = RuntimeAuthSessionRunner()
    authRunner.launcher = launcher
    authRunner.probeRunner = StubBinaryRunner()
    authRunner.detectExecutable = { _ in "" }
    authRunner.sleep = { _ in }
    return RuntimeSetupModel(
        runtimes: guideRuntimes,
        defaults: defaults,
        probe: { prerequisite, _ in statuses.status(for: prerequisite.binary) },
        checkReadiness: { _ in RuntimeReadinessReport(checks: []) },
        installer: RuntimeCLIInstaller(runner: StubBinaryRunner(), detectExecutable: { _ in "" }),
        authRunner: authRunner,
        copyToPasteboard: { pasteboard.append($0) },
        availabilityCache: RuntimeReadinessStateCache()
    )
}

@MainActor
private func waitUntil(_ condition: @MainActor () -> Bool, maxIterations: Int = 2_000) async {
    var iterations = 0
    while !condition() && iterations < maxIterations {
        iterations += 1
        await Task.yield()
        try? await Task.sleep(nanoseconds: 1_000_000)
    }
}

@MainActor
@Suite("Runtime setup install guide")
struct RuntimeSetupInstallGuideTests {
    @Test("No runtime on this Mac shows the guide once the first check lands")
    func noRuntimeShowsGuideAfterFirstCheck() async {
        let model = makeGuideModel(statuses: StatusBox([:]))
        #expect(!model.showsInstallGuide, "nothing is known before the first check")

        await model.refreshAndWait(force: false)

        #expect(model.showsInstallGuide)
        #expect(model.installGuideEntries.map(\.id) == [.claudeCode, .copilotCLI, .codexCLI])
    }

    @Test("Any installed runtime keeps the chooser")
    func installedRuntimeKeepsChooser() async {
        let model = makeGuideModel(statuses: StatusBox(["codex": .unauthenticated(detail: "signed out")]))
        await model.refreshAndWait(force: false)
        #expect(!model.showsInstallGuide)
    }

    @Test("Copy puts the vendor command on the pasteboard and never runs it")
    func copyOnlyCopies() {
        let launcher = RecordingLauncher()
        let pasteboard = PasteboardRecorder()
        let model = makeGuideModel(statuses: StatusBox([:]), launcher: launcher, pasteboard: pasteboard)

        model.copyInstallCommand(for: .claudeCode)
        #expect(pasteboard.strings == ["curl -fsSL https://claude.ai/install.sh | bash"])
        #expect(model.lastCopiedInstallCommand == .claudeCode)

        model.copyInstallCommand(for: .cursorCLI)
        #expect(pasteboard.strings.count == 1, "a page-only runtime has nothing to copy")
        #expect(model.lastCopiedInstallCommand == .claudeCode)

        model.openTerminalForInstall()
        #expect(launcher.opened == 1)
        #expect(launcher.launched.isEmpty, "ASTRA opens Terminal empty; the user pastes the command")
        #expect(model.installState == nil)
    }

    @Test("Check again finds a runtime installed while the window stays open")
    func checkAgainFindsNewInstall() async {
        let statuses = StatusBox([:])
        let model = makeGuideModel(statuses: statuses)
        await model.refreshAndWait(force: false)
        #expect(model.showsInstallGuide)

        statuses.set("claude", .healthy(path: "/Users/test/.local/bin/claude", version: "2.0"))
        model.refresh(force: true)
        await waitUntil { !model.showsInstallGuide && !model.isRefreshing }

        #expect(!model.showsInstallGuide)
        #expect(model.isInstalled(.claudeCode))
        #expect(model.selectedRuntime == .claudeCode)
    }

    @Test("Sign in after Check again runs the binary that was found")
    func signInUsesTheFoundBinary() async {
        let statuses = StatusBox([:])
        let launcher = RecordingLauncher()
        let model = makeGuideModel(statuses: statuses, launcher: launcher)
        await model.refreshAndWait(force: false)

        statuses.set("claude", .unverified(path: "/Users/test/.local/bin/claude", detail: "not signed in"))
        model.refresh(force: true)
        await waitUntil { !model.showsInstallGuide && !model.isRefreshing }

        model.signIn(.claudeCode)
        await waitUntil { !launcher.launched.isEmpty }
        model.cancelSignIn()

        #expect(launcher.launched == ["'/Users/test/.local/bin/claude' /login"], "a new Terminal may not have ~/.local/bin on its PATH")
    }

    @Test("Coming back to ASTRA re-checks only while no runtime is installed")
    func activationRechecksOnlyWhileGuideIsUp() async {
        let statuses = StatusBox([:])
        let model = makeGuideModel(statuses: statuses)
        await model.refreshAndWait(force: false)
        #expect(model.showsInstallGuide)

        statuses.set("copilot", .healthy(path: "/Users/test/.local/bin/copilot", version: "1.0"))
        model.handleAppActivation()
        await waitUntil { !model.showsInstallGuide && !model.isRefreshing }
        #expect(!model.showsInstallGuide)
        #expect(model.isInstalled(.copilotCLI))

        let probesAfterInstall = statuses.probeCount
        model.handleAppActivation()
        await waitUntil({ model.isRefreshing }, maxIterations: 20)
        #expect(statuses.probeCount == probesAfterInstall, "an installed runtime does not re-probe on every activation")
    }
}

// MARK: - Quit while the setup sheet is up

@MainActor
@Suite("Application termination while modal")
struct ApplicationTerminationWhileModalTests {
    @Test("A marked view lets its window quit while modal")
    func markedViewClearsTerminationGuard() {
        let window = makeWindow()
        #expect(window.preventsApplicationTerminationWhenModal, "AppKit's default blocks quitting")

        let host = NSHostingView(rootView: Color.clear.allowsApplicationTerminationWhileModal())
        window.contentView = host
        host.layoutSubtreeIfNeeded()

        #expect(!window.preventsApplicationTerminationWhenModal)
    }

    @Test("An unmarked window keeps AppKit's default")
    func unmarkedWindowKeepsDefault() {
        let window = makeWindow()
        let host = NSHostingView(rootView: Color.clear)
        window.contentView = host
        host.layoutSubtreeIfNeeded()

        #expect(window.preventsApplicationTerminationWhenModal)
    }

    private func makeWindow() -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 200, height: 120),
            styleMask: [.titled],
            backing: .buffered,
            defer: true
        )
        window.isReleasedWhenClosed = false
        return window
    }
}
