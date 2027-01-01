import Foundation
import Testing
import ASTRACore
import ASTRAModels
@testable import ASTRA

/// What a check may be called a problem for, and what never is.
@Suite("Capability attention rules")
struct CapabilityAttentionRulesTests {
    private func googleCloud() throws -> PluginPackage {
        try #require(PluginCatalog.builtInPackages.first { $0.id == "gcloud-workflow" })
    }

    private func finding(
        _ status: HealthStatus?, check index: Int = 1, isOnline: Bool = true
    ) throws -> CapabilityFinding {
        let package = try googleCloud()
        let (prerequisite, component) = PluginManifestConverter.setupComponents(of: package)[index]
        return CapabilityAttentionRules.finding(
            for: prerequisite, component: component, status: status,
            package: package, folder: "/example", isOnline: isOnline)
    }

    /// What each check of a capability says, in the order of its checks.
    private func findings(
        of package: PluginPackage, statuses: [String: HealthStatus]
    ) -> [(checkID: String, finding: CapabilityFinding)] {
        PluginManifestConverter.setupComponents(of: package).map { prerequisite, component in
            (prerequisite.id, CapabilityAttentionRules.finding(
                for: prerequisite, component: component, status: statuses[prerequisite.id],
                package: package, folder: "/example", isOnline: true))
        }
    }

    private func problem(_ finding: CapabilityFinding) throws -> CapabilityProblem {
        guard case .problem(let problem) = finding else {
            Issue.record("No problem: \(finding)")
            throw CancellationError()
        }
        return problem
    }

    // MARK: No false alarm

    @Test("A check that passed, or that ASTRA does not run, is not a problem")
    func uncertainIsQuiet() throws {
        #expect(try finding(nil) == .works)
        #expect(try finding(.notChecked(detail: "not checked")) == .works)
        #expect(try finding(.healthy(path: "/opt/example/gcloud", version: "1")) == .works)
    }

    @Test("A slow or broken check keeps what was known")
    func noAnswerKeepsTheKnown() throws {
        #expect(try finding(.unverified(path: "/opt/example/gcloud", detail: "No answer within 20s")) == .noAnswer)
        #expect(try finding(.unresponsive(detail: "timed out after 3s")) == .noAnswer)
        // The cache turns a sign-in check that got no answer into "signed out".
        for detail in ["timed out after 3s", "cancelled", "exit 1: error connecting to api.example.org"] {
            #expect(try finding(.unauthenticated(detail: detail)) == .noAnswer, "\(detail)")
        }
    }

    @Test("Without a network nobody is signed out")
    func offline() throws {
        #expect(try finding(.unauthenticated(detail: "no active account"), isOnline: false) == .noAnswer)
        #expect(try finding(
            .authorizationRequired(detail: "SSO", authorizationURL: nil), isOnline: false) == .noAnswer)
        // A program is missing with a network and without one.
        #expect(try problem(finding(.missingBinary, isOnline: false)).need == .program)
    }

    @Test("What was known stays only for the check that gave no answer")
    func knownBelongsToItsCheck() throws {
        let signedOut = try problem(finding(.unauthenticated(detail: "no active account")))
        let login = try #require(signedOut.checkID)
        #expect(CapabilityAttentionRules.problem(
            findings: [("program", .works), (login, .noAnswer)], known: signedOut) == signedOut)
        #expect(CapabilityAttentionRules.problem(findings: [(login, .works)], known: signedOut) == nil)
        #expect(CapabilityAttentionRules.problem(findings: [(login, .noAnswer)], known: nil) == nil)
        #expect(CapabilityAttentionRules.problem(findings: [("other", .noAnswer)], known: signedOut) == nil)
    }

    // MARK: Problems

    @Test("A sign-in names its capability and shows the command it runs")
    func signedOut() throws {
        let problem = try problem(finding(.unauthenticated(detail: "no active account")))
        #expect(problem.need == .signIn)
        #expect(problem.capabilityName == "Google Cloud")
        #expect(problem.shownCommand == "gcloud auth login")
        #expect(problem.repairID == "sign-in:gcloud auth login")
        #expect(problem.stateText == "Needs sign-in")
    }

    @Test("The first check that fails is the one to repair")
    func firstFailureWins() throws {
        let missing = try finding(.missingBinary, check: 0)
        let signedOut = try finding(.unauthenticated(detail: "no active account"))
        let shown = CapabilityAttentionRules.problem(
            findings: [("program", missing), ("login", signedOut)], known: nil)
        #expect(shown?.need == .program)
        #expect(shown?.repairID == "program:gcloud")
        #expect(shown?.stateText == "Needs setup")
    }

    @Test("A missing program offers Install, an expired sign-in offers Sign in, and a working one offers nothing")
    func repairFitsWhatIsBroken() throws {
        let package = try googleCloud()
        let program = try #require(package.prerequisites.first { $0.displayName == "Google Cloud CLI" })
        let login = try #require(package.prerequisites.first { $0.displayName == "Google Cloud login" })
        let found = HealthStatus.healthy(path: "/opt/example/gcloud", version: "512.0")
        func offered(_ statuses: [String: HealthStatus]) -> CapabilityProblem? {
            CapabilityAttentionRules.problem(findings: findings(of: package, statuses: statuses), known: nil)
        }

        let install = try #require(offered([program.id: .missingBinary]))
        #expect(install.need == .program)
        #expect(install.repair?.verb == "Install")
        #expect(install.repair?.strategy == .url)
        #expect(install.repair?.url?.host == "cloud.google.com")

        let signIn = try #require(offered([
            program.id: found, login.id: .unauthenticated(detail: "Reauthentication required")
        ]))
        #expect(signIn.need == .signIn)
        #expect(signIn.repair?.verb == "Sign in")
        #expect(signIn.repair?.command == "gcloud auth login")
        // The check that says when the sign-in worked is the one that failed.
        #expect(signIn.repair?.checkArguments == ["config", "config-helper", "--format=value(credential.token_expiry)"])
        #expect(signIn.repair?.checkExpect == "stdoutNonEmpty")
        #expect(signIn.repair?.checkTimeout == 20)

        #expect(offered([program.id: found, login.id: found]) == nil)
    }

    @Test("A check that failed gives its own repair when another has the same name")
    func repairOfTheSameName() throws {
        var package = try googleCloud()
        let first = CLIPrerequisite(binary: "gcloud", displayName: "CLI", purpose: "", authHint: "Run `gcloud auth login`.")
        let second = CLIPrerequisite(binary: "gh", displayName: "CLI", purpose: "", authHint: "Run `gh auth login`.")
        package.prerequisites = [first, second]
        let problem = CapabilityAttentionRules.problem(findings: findings(of: package, statuses: [
            first.id: .healthy(path: "/opt/example/gcloud", version: "512.0"),
            second.id: .unauthenticated(detail: "Not logged in")
        ]), known: nil)
        #expect(problem?.need == .signIn)
        #expect(problem?.checkID == second.id)
        #expect(problem?.repair?.command == "gh auth login")
        #expect(problem?.repair?.checkBinary == "gh")
    }

    @Test("Two checks with one ID each say what their own setup offers")
    func repairOfTheSameCheck() throws {
        var package = try googleCloud()
        let arguments = ["auth", "status", "--hostname", "github.com"]
        package.prerequisites = [
            CLIPrerequisite(binary: "gh", livenessArgs: arguments, displayName: "GitHub (read)", purpose: ""),
            CLIPrerequisite(
                binary: "gh", livenessArgs: arguments, displayName: "GitHub (write)", purpose: "",
                authHint: "Run `gh auth login --hostname github.com --web`."
            )
        ]
        let id = package.prerequisites[0].id
        #expect(package.prerequisites[1].id == id)
        let found = findings(of: package, statuses: [id: .unauthenticated(detail: "expired")])
        try #require(found.count == 2)
        let read = try problem(found[0].finding), write = try problem(found[1].finding)
        #expect(read.subject == "GitHub (read)")
        #expect(read.need == .setup && read.repair?.executionCommand == nil)
        #expect(write.subject == "GitHub (write)")
        #expect(write.need == .signIn)
        #expect(write.repair?.command == "gh auth login --hostname github.com --web")
    }

    @Test("The check that finds the program says nothing about the account")
    func programIsNotAccount() throws {
        let checks = PluginManifestConverter.setupComponents(of: try googleCloud()).map(\.prerequisite)
        #expect(checks.map(CapabilityAttentionRules.asksForAccount) == [false, true])
    }

    // MARK: Keys

    @Test("A locked Keychain is not a missing key")
    func keys() {
        let required: Set = ["TRACKER_EMAIL", "TRACKER_TOKEN"]
        func need(missing: [String] = [], unreadable: [String] = [], refused: Bool = false) -> (CapabilityNeed, [String])? {
            CapabilityAttentionRules.keyNeed(
                required: required, missing: missing, unreadable: unreadable, isRefused: refused
            ).map { ($0.need, $0.keys) }
        }
        #expect(need() == nil)
        #expect(need(unreadable: ["TRACKER_TOKEN"])?.0 == .keyUnreadable)
        #expect(need(missing: ["TRACKER_TOKEN"])?.0 == .key)
        #expect(need(missing: ["TRACKER_TOKEN"])?.1 == ["TRACKER_TOKEN"])
        // A value the capability does not ask for is not a problem.
        #expect(need(missing: ["OLD_SETTING"], unreadable: ["OTHER"]) == nil)
        // Refused: the token is entered again, and not the address with it.
        #expect(need(refused: true)?.0 == .key)
        #expect(need(refused: true)?.1 == ["TRACKER_TOKEN"])
    }

    @Test("A field has a name to read, and hides only what is secret", arguments: [
        ("JIRA_API_TOKEN", "Jira API token", true),
        ("JIRA_EMAIL", "Jira email", false),
        ("SERVICE_USERNAME", "Service username", false),
        ("USER_TOKEN", "User token", true)
    ])
    func fields(key: String, label: String, isSecret: Bool) {
        let field = CapabilityRepairField(key: key)
        #expect(field.label == label)
        #expect(field.isSecret == isSecret)
    }
}

/// The words of the notice in each step and each place.
@Suite("Capability repair words")
struct CapabilityRepairWordsTests {
    private func signIn() -> CapabilityProblem {
        var problem = CapabilityProblem(
            packageID: "cloud", capabilityName: "Example cloud", need: .signIn, repairID: "sign-in:example login")
        problem.repair = RepairAction(
            strategy: .terminal, componentName: "Example cloud", title: "", verb: "Sign in", detail: "",
            command: "gcloud auth login", checkBinary: "gcloud")
        return problem
    }

    private func key(_ need: CapabilityNeed = .key) -> CapabilityProblem {
        .ofConnection(UUID(), name: "Example tickets", need: need, keys: ["TRACKER_TOKEN"], package: ExampleTracker.package)
    }

    private func words(
        _ problem: CapabilityProblem, _ step: CapabilityRepairStep, _ place: CapabilityRepairPlace = .composer
    ) -> CapabilityRepairWords {
        CapabilityRepairWords(problem: problem, step: step, place: place)
    }

    @Test("The notice says what is wrong, what it means here, and has one button")
    func ask() {
        #expect(words(signIn(), .ask) == .init(
            "Example cloud needs you to sign in", "Tasks that use it cannot run.", button: "Sign in"))
        #expect(words(signIn(), .ask, .task(isStarted: true)).detail == "This task stopped here.")
        #expect(words(signIn(), .ask, .task(isStarted: false)).detail == "This task did not start.")
        #expect(words(key(), .ask) == .init(
            "Example tracker needs a new key for Example tickets", "Tasks that use it cannot run.", button: "Add key"))
    }

    @Test("A row has the name as its title, for its place in the list")
    func row() {
        #expect(words(signIn(), .ask, .row).title == "Example cloud")
        #expect(words(key(), .ask, .row).title == "Example tickets")
        #expect(words(key(), .ask, .row).detail == "Its key does not work. One new key repairs it in every workspace.")
    }

    @Test("A key that cannot be read is never called missing")
    func unreadable() {
        let problem = key(.keyUnreadable)
        #expect(words(problem, .ask).title == "ASTRA cannot read the key for Example tickets")
        #expect(words(problem, .ask).button == "Check again")
        // The Keychain said no twice: only a new entry helps then.
        #expect(words(problem, .failed(.stillBroken)).button == "Add key")
    }

    @Test("No button while a step has its own, or has nothing to press")
    func buttons() {
        for problem in [signIn(), key()] {
            #expect(words(problem, .confirm).button == nil)
            #expect(words(problem, .checking(isCopied: false)).button == nil)
            #expect(words(problem, .done(unchecked: nil)).button == nil)
            #expect(words(problem, .failed(.stillBroken)).button == "Try again")
        }
    }

    @Test("When ASTRA may not use Terminal the person is told to paste")
    func copied() {
        #expect(words(signIn(), .checking(isCopied: true)).detail.contains("Paste it in Terminal"))
        #expect(!words(signIn(), .checking(isCopied: false)).detail.contains("Paste"))
    }

    @Test("Only a checked repair says that it works")
    func done() {
        #expect(words(key(), .done(unchecked: nil)).title == "Example tickets works again")
        #expect(words(key(), .done(unchecked: nil), .task(isStarted: true)).detail == "Resume to continue this task.")
        for result in [CapabilityConnectionCheck.Result.noAnswer, .serviceError, .addressProblem, .notCheckable] {
            let sentence = CapabilityConnectionCheck(result: result, date: Date()).sentence
            #expect(words(key(), .done(unchecked: sentence)) == .init(
                "The new key for Example tickets is saved", sentence))
        }
    }

    @Test("A key can be saved when each field has a value, without the spaces of a paste")
    func form() {
        let fields = ["TRACKER_EMAIL", "TRACKER_TOKEN"].map(CapabilityRepairField.init(key:))
        #expect(!CapabilityRepairKeyForm.isComplete(["TRACKER_TOKEN": "example"], fields: fields))
        #expect(!CapabilityRepairKeyForm.isComplete(["TRACKER_TOKEN": "example", "TRACKER_EMAIL": " \n"], fields: fields))
        let typed = ["TRACKER_TOKEN": " example\n", "TRACKER_EMAIL": "person@example.org"]
        #expect(CapabilityRepairKeyForm.isComplete(typed, fields: fields))
        #expect(CapabilityRepairKeyForm.cleaned(typed, fields: fields)
            == ["TRACKER_TOKEN": "example", "TRACKER_EMAIL": "person@example.org"])
    }

    @Test("A save that was refused leaves what the person typed, and says why")
    func refusedSave() {
        let fields = ["TRACKER_EMAIL", "TRACKER_TOKEN"].map(CapabilityRepairField.init(key:))
        var entry = CapabilityRepairKeyEntry()
        var calls: [[String: String]] = []
        entry.values = ["TRACKER_TOKEN": " example\n"]
        entry.save(fields) { calls.append($0); return nil }
        #expect(calls.isEmpty)

        entry.values["TRACKER_EMAIL"] = "person@example.org"
        let typed = entry.values
        entry.save(fields) { calls.append($0); return "Save or discard your open edits first." }
        #expect(entry.values == typed)
        #expect(entry.refusal == "Save or discard your open edits first.")

        entry.save(fields) { calls.append($0); return nil }
        #expect(entry == CapabilityRepairKeyEntry())
        #expect(calls == Array(repeating: ["TRACKER_TOKEN": "example", "TRACKER_EMAIL": "person@example.org"], count: 2))
    }

    @Test("Resume sends an undelivered message again, and continues a session that has begun", arguments: [
        (CapabilityStopReason.connectionCheckFailed, true, CapabilityResume.retry),
        (.connectionCheckFailed, false, .retry),
        (.resourcesMissing, true, .retry),
        (.sessionExpired, true, .resume),
        (.sessionExpired, false, .retry)
    ])
    func resume(reason: CapabilityStopReason, hasSession: Bool, expected: CapabilityResume) {
        #expect(CapabilityResume(reason: reason, hasProviderSession: hasSession) == expected)
    }
}
