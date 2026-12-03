import Testing
import Foundation
@testable import ASTRA
import ASTRACore

// MARK: - Stub runner

/// Stub BinaryRunner that returns canned results per (path, args) key.
/// Tests configure expectations up-front; the stub records calls so tests
/// can assert ordering (which → liveness → semantic).
actor StubBinaryRunner: BinaryRunner {
    struct Call: Equatable {
        let path: String
        let args: [String]
    }

    private var responses: [String: RunResult] = [:]
    private var calls: [Call] = []
    /// Parallel to `calls` (same index), captured separately so `Call` and
    /// its widely-shared `Equatable` conformance stay unchanged for every
    /// existing `Call(path:args:)` construction across other test files.
    private var environments: [[String: String]?] = []
    private var timeouts: [TimeInterval] = []

    func setResponse(forKey key: String, result: RunResult) {
        responses[key] = result
    }

    func recordedCalls() -> [Call] { calls }

    /// Environments passed to each call, in the same order as `recordedCalls()`.
    func recordedEnvironments() -> [[String: String]?] { environments }

    /// Timeouts passed to each call, in the same order as `recordedCalls()`.
    func recordedTimeouts() -> [TimeInterval] { timeouts }

    nonisolated func run(
        path: String,
        args: [String],
        timeout: TimeInterval,
        environment: [String: String]?
    ) async -> RunResult {
        await record(path: path, args: args, timeout: timeout, environment: environment)
        return await response(for: key(path: path, args: args))
    }

    private func record(
        path: String,
        args: [String],
        timeout: TimeInterval,
        environment: [String: String]?
    ) {
        calls.append(Call(path: path, args: args))
        environments.append(environment)
        timeouts.append(timeout)
    }

    private func response(for key: String) -> RunResult {
        responses[key] ?? RunResult(
            outcome: .exited(code: 127),
            stdout: "",
            stderr: "stub: no response configured for \(key)"
        )
    }

    nonisolated private func key(path: String, args: [String]) -> String {
        "\(path) \(args.joined(separator: " "))"
    }
}

private func makeStub(responses: [(String, RunResult)]) async -> StubBinaryRunner {
    let stub = StubBinaryRunner()
    for (key, result) in responses {
        await stub.setResponse(forKey: key, result: result)
    }
    return stub
}

// MARK: - Health checker cases

@Suite("EnvironmentHealthChecker")
struct EnvironmentHealthCheckerTests {

    @Test("Missing binary when which exits non-zero")
    func missingBinary_whichFails() async {
        let stub = await makeStub(responses: [
            ("/usr/bin/env which fakebin", RunResult(outcome: .exited(code: 1), stdout: "", stderr: ""))
        ])
        let checker = EnvironmentHealthChecker(runner: stub)
        let status = await checker.check(binary: "fakebin")
        #expect(status == .missingBinary)
    }

    @Test("Missing binary when which succeeds but stdout is empty")
    func missingBinary_whichEmpty() async {
        let stub = await makeStub(responses: [
            ("/usr/bin/env which fakebin", RunResult(outcome: .exited(code: 0), stdout: "   \n", stderr: ""))
        ])
        let checker = EnvironmentHealthChecker(runner: stub)
        let status = await checker.check(binary: "fakebin")
        #expect(status == .missingBinary)
    }

    @Test("Fallback scan finds Homebrew-style binary when GUI PATH misses it")
    func fallbackScanFindsHomebrewStyleBinary() async {
        let fallbackPath = "/opt/homebrew/bin/gh"
        let stub = await makeStub(responses: [
            ("/usr/bin/env which gh", RunResult(outcome: .exited(code: 1), stdout: "", stderr: "")),
            ("\(fallbackPath) --version",
             RunResult(outcome: .exited(code: 0), stdout: "gh version 2.80.0\n", stderr: ""))
        ])
        let checker = EnvironmentHealthChecker(
            runner: stub,
            fallbackDirectories: ["/opt/homebrew/bin"],
            isExecutable: { $0 == fallbackPath }
        )

        let status = await checker.check(binary: "gh")

        guard case .healthy(let path, let version) = status else {
            Issue.record("Expected .healthy, got \(status)")
            return
        }
        #expect(path == fallbackPath)
        #expect(version == "gh version 2.80.0")
    }

    @Test("Healthy path + version when liveness exits 0")
    func healthy() async {
        let stub = await makeStub(responses: [
            ("/usr/bin/env which gcloud",
             RunResult(outcome: .exited(code: 0), stdout: "/opt/homebrew/bin/gcloud\n", stderr: "")),
            ("/opt/homebrew/bin/gcloud --version",
             RunResult(outcome: .exited(code: 0), stdout: "Google Cloud SDK 461.0.0\nbq 2.0.100\n", stderr: ""))
        ])
        let checker = EnvironmentHealthChecker(runner: stub)
        let status = await checker.check(binary: "gcloud")
        guard case .healthy(let path, let version) = status else {
            Issue.record("Expected .healthy, got \(status)")
            return
        }
        #expect(path == "/opt/homebrew/bin/gcloud")
        #expect(version == "Google Cloud SDK 461.0.0")
    }

    @Test("Unresponsive when liveness times out")
    func unresponsive_timeout() async {
        let stub = await makeStub(responses: [
            ("/usr/bin/env which gcloud",
             RunResult(outcome: .exited(code: 0), stdout: "/usr/local/bin/gcloud\n", stderr: "")),
            ("/usr/local/bin/gcloud --version",
             RunResult(outcome: .timedOut, stdout: "", stderr: ""))
        ])
        let checker = EnvironmentHealthChecker(runner: stub)
        let status = await checker.check(binary: "gcloud", timeout: 2)
        guard case .unresponsive(let detail) = status else {
            Issue.record("Expected .unresponsive, got \(status)")
            return
        }
        #expect(detail.contains("timed out"))
    }

    @Test("Unresponsive when liveness exits non-zero")
    func unresponsive_nonZeroExit() async {
        let stub = await makeStub(responses: [
            ("/usr/bin/env which node",
             RunResult(outcome: .exited(code: 0), stdout: "/opt/broken\n", stderr: "")),
            ("/opt/broken --version",
             RunResult(outcome: .exited(code: 2), stdout: "", stderr: "dylib not found: libfoo"))
        ])
        let checker = EnvironmentHealthChecker(runner: stub)
        let status = await checker.check(binary: "node")
        guard case .unresponsive(let detail) = status else {
            Issue.record("Expected .unresponsive, got \(status)")
            return
        }
        #expect(detail.contains("exit 2"))
        #expect(detail.contains("dylib not found"))
    }

    @Test("Unresponsive when liveness fails to launch")
    func unresponsive_launchFailed() async {
        let stub = await makeStub(responses: [
            ("/usr/bin/env which jq",
             RunResult(outcome: .exited(code: 0), stdout: "/var/tmp/ghost\n", stderr: "")),
            ("/var/tmp/ghost --version",
             RunResult(outcome: .launchFailed("permission denied"), stdout: "", stderr: ""))
        ])
        let checker = EnvironmentHealthChecker(runner: stub)
        let status = await checker.check(binary: "jq")
        guard case .unresponsive(let detail) = status else {
            Issue.record("Expected .unresponsive, got \(status)")
            return
        }
        #expect(detail.contains("permission denied"))
    }

    @Test("Semantic stdoutNonEmpty: unauthenticated when stdout is blank")
    func semantic_unauthenticated() async {
        let stub = await makeStub(responses: [
            ("/usr/bin/env which gcloud",
             RunResult(outcome: .exited(code: 0), stdout: "/opt/homebrew/bin/gcloud\n", stderr: "")),
            ("/opt/homebrew/bin/gcloud auth list --format=value(account)",
             RunResult(outcome: .exited(code: 0), stdout: "\n", stderr: ""))
        ])
        let checker = EnvironmentHealthChecker(runner: stub)
        let status = await checker.check(
            binary: "gcloud",
            livenessArgs: ["auth", "list", "--format=value(account)"],
            semantic: .stdoutNonEmpty
        )
        guard case .unauthenticated(let detail) = status else {
            Issue.record("Expected .unauthenticated, got \(status)")
            return
        }
        #expect(detail == "no active account")
    }

    @Test("Semantic stdoutNonEmpty: healthy when stdout has a value")
    func semantic_authenticated() async {
        let stub = await makeStub(responses: [
            ("/usr/bin/env which gcloud",
             RunResult(outcome: .exited(code: 0), stdout: "/opt/homebrew/bin/gcloud\n", stderr: "")),
            ("/opt/homebrew/bin/gcloud auth list --format=value(account)",
             RunResult(outcome: .exited(code: 0), stdout: "user@example.invalid\n", stderr: ""))
        ])
        let checker = EnvironmentHealthChecker(runner: stub)
        let status = await checker.check(
            binary: "gcloud",
            livenessArgs: ["auth", "list", "--format=value(account)"],
            semantic: .stdoutNonEmpty
        )
        guard case .healthy = status else {
            Issue.record("Expected .healthy, got \(status)")
            return
        }
    }

    @Test("Semantic stderrNoDaemonError catches docker daemon down")
    func semantic_dockerDaemonDown() async {
        let stub = await makeStub(responses: [
            ("/usr/bin/env which docker",
             RunResult(outcome: .exited(code: 0), stdout: "/opt/homebrew/bin/docker\n", stderr: "")),
            ("/opt/homebrew/bin/docker version --format {{.Client.Version}}",
             RunResult(
                outcome: .exited(code: 0),
                stdout: "24.0.7\n",
                stderr: "Cannot connect to the Docker daemon at unix:///var/run/docker.sock."
             ))
        ])
        let checker = EnvironmentHealthChecker(runner: stub)
        let status = await checker.check(
            binary: "docker",
            livenessArgs: ["version", "--format", "{{.Client.Version}}"],
            semantic: .stderrNoDaemonError
        )
        guard case .unauthenticated(let detail) = status else {
            Issue.record("Expected .unauthenticated, got \(status)")
            return
        }
        #expect(detail == "daemon unreachable")
    }

    @Test("PATH override is passed to which")
    func overridePATH() async {
        let stub = StubBinaryRunner()
        await stub.setResponse(
            forKey: "/usr/bin/env which tool",
            result: RunResult(outcome: .exited(code: 1), stdout: "", stderr: "")
        )
        let checker = EnvironmentHealthChecker(runner: stub, overridePath: "/custom/bin")
        _ = await checker.check(binary: "tool")
        // We can't inspect the environment from the recorded call in this
        // stub, but we can at least confirm `which` was invoked.
        let calls = await stub.recordedCalls()
        #expect(calls.count == 1)
        #expect(calls.first?.args == ["which", "tool"])
    }

    @Test("Call ordering: which first, then liveness")
    func callOrdering() async {
        let stub = await makeStub(responses: [
            ("/usr/bin/env which gcloud",
             RunResult(outcome: .exited(code: 0), stdout: "/opt/homebrew/bin/gcloud\n", stderr: "")),
            ("/opt/homebrew/bin/gcloud --version",
             RunResult(outcome: .exited(code: 0), stdout: "Google Cloud SDK 461.0.0\n", stderr: ""))
        ])
        let checker = EnvironmentHealthChecker(runner: stub)
        _ = await checker.check(binary: "gcloud")
        let calls = await stub.recordedCalls()
        #expect(calls.count == 2)
        #expect(calls[0].args == ["which", "gcloud"])
        #expect(calls[1].args == ["--version"])
    }

    // MARK: Slow-start prerequisites

    private static let gcloudWhich = (
        "/usr/bin/env which gcloud",
        RunResult(outcome: .exited(code: 0), stdout: "/opt/homebrew/bin/gcloud\n", stderr: "")
    )
    private static let gcloudCredentialRefresh = "/opt/homebrew/bin/gcloud config config-helper --format=value(credential.token_expiry)"

    @Test("Slow-start prerequisite gets its own budget; no answer leaves it usable")
    func slowStart_versionTimeoutIsUnverified() async {
        let stub = await makeStub(responses: [
            Self.gcloudWhich,
            ("/opt/homebrew/bin/gcloud --version", RunResult(outcome: .timedOut, stdout: "", stderr: ""))
        ])
        let checker = EnvironmentHealthChecker(runner: stub)

        let status = await checker.check(CommonCLIPrerequisites.gcloud)

        guard case .unverified(let path, let detail) = status else {
            Issue.record("Expected .unverified, got \(status)")
            return
        }
        #expect(status.isUsable)
        #expect(path == "/opt/homebrew/bin/gcloud")
        #expect(detail == "No answer within 20s; not verified")
        #expect(await stub.recordedTimeouts().last == CommonCLIPrerequisites.gcloudSlowStartTimeout)
    }

    @Test("Slow-start auth probe that gets no answer is not reported as signed out")
    func slowStart_authTimeoutIsNotUnauthenticated() async {
        let stub = await makeStub(responses: [
            Self.gcloudWhich,
            (Self.gcloudCredentialRefresh, RunResult(outcome: .timedOut, stdout: "", stderr: ""))
        ])
        let checker = EnvironmentHealthChecker(runner: stub)

        let status = await checker.check(CommonCLIPrerequisites.gcloudAuth)

        guard case .unverified = status else {
            Issue.record("Expected .unverified, got \(status)")
            return
        }
    }

    @Test("Slow-start prerequisite still fails on a real answer")
    func slowStart_realAnswersStillFail() async {
        let stub = await makeStub(responses: [
            Self.gcloudWhich,
            (Self.gcloudCredentialRefresh, RunResult(outcome: .exited(code: 0), stdout: "\n", stderr: "")),
            ("/opt/homebrew/bin/gcloud --version",
             RunResult(outcome: .exited(code: 1), stdout: "", stderr: "ERROR: python not found"))
        ])
        let checker = EnvironmentHealthChecker(runner: stub)

        #expect(await checker.check(CommonCLIPrerequisites.gcloudAuth) == .unauthenticated(detail: "no active account"))
        let version = await checker.check(CommonCLIPrerequisites.gcloud)
        guard case .unresponsive(let detail) = version else {
            Issue.record("Expected .unresponsive, got \(version)")
            return
        }
        #expect(detail.contains("exit 1"))
    }

    @Test("Prerequisite without a slow-start budget keeps the short timeout and fails on no answer")
    func noSlowStart_timeoutIsUnresponsive() async {
        let stub = await makeStub(responses: [
            ("/usr/bin/env which gh",
             RunResult(outcome: .exited(code: 0), stdout: "/opt/homebrew/bin/gh\n", stderr: "")),
            ("/opt/homebrew/bin/gh --version", RunResult(outcome: .timedOut, stdout: "", stderr: ""))
        ])
        let checker = EnvironmentHealthChecker(runner: stub)

        let status = await checker.check(CommonCLIPrerequisites.githubCLI)

        #expect(status == .unresponsive(detail: "timed out after 3s"))
        #expect(await stub.recordedTimeouts().last == EnvironmentHealthChecker.defaultLivenessTimeout)
    }

    @Test("Both probe steps run with the probe environment; without one they inherit ASTRA's")
    func probeEnvironment_reachesWhichAndLiveness() async {
        let runPATH = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
        let given = await makeStub(responses: [
            Self.gcloudWhich,
            ("/opt/homebrew/bin/gcloud --version", RunResult(outcome: .exited(code: 0), stdout: "Google Cloud SDK 589.0.0\n", stderr: ""))
        ])
        let checker = EnvironmentHealthChecker(runner: given, probeEnvironment: { ["PATH": runPATH] })
        #expect(await checker.check(CommonCLIPrerequisites.gcloud).isUsable)
        #expect(await given.recordedEnvironments() == [["PATH": runPATH], ["PATH": runPATH]])

        let inherited = await makeStub(responses: [Self.gcloudWhich])
        _ = await EnvironmentHealthChecker(runner: inherited).check(CommonCLIPrerequisites.gcloud)
        #expect(await inherited.recordedEnvironments() == [nil, nil])
    }

    /// Opened from Finder, the Dock or by Sparkle, ASTRA has launchd's
    /// `/usr/bin:/bin:/usr/sbin:/sbin`. Run with that, `gcloud` found only
    /// macOS's Python 3.9 and refused to load, so every launch that checked
    /// the Google Cloud package failed while its run would have worked.
    @Test("App CLI probes run with a task run's PATH, not the one ASTRA inherited")
    func runEnvironment_carriesTheRunPATH() async throws {
        let stub = await makeStub(responses: [
            Self.gcloudWhich,
            (Self.gcloudCredentialRefresh, RunResult(outcome: .exited(code: 0), stdout: "2026-12-04T00:00:00Z\n", stderr: ""))
        ])
        let status = await EnvironmentHealthChecker.runEnvironment(runner: stub, isInstalled: { _ in true })
            .check(CommonCLIPrerequisites.gcloudAuth)

        #expect(status.isUsable)
        let environments = await stub.recordedEnvironments()
        #expect(environments.count == 2)
        for environment in environments {
            let path = try #require(environment?["PATH"]).split(separator: ":").map(String.init)
            for directory in RuntimeProcessEnvironment.wellKnownDirectories {
                #expect(path.contains(directory), "probe PATH lacks \(directory)")
            }
        }
    }

    @Test("App code builds its CLI checkers with the run environment")
    func appCheckers_useTheRunEnvironment() throws {
        var root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        while !FileManager.default.fileExists(atPath: root.appendingPathComponent("Package.swift").path) {
            guard root.path != "/" else { throw CocoaError(.fileNoSuchFile) }
            root = root.deletingLastPathComponent()
        }
        let sources = try #require(FileManager.default.enumerator(at: root.appendingPathComponent("Astra"), includingPropertiesForKeys: nil))
        var inheriting: [String] = []
        for case let file as URL in sources where file.pathExtension == "swift" {
            let text = try String(contentsOf: file, encoding: .utf8)
            // The factory itself is the one place that calls the initializer.
            let calls = text.components(separatedBy: "EnvironmentHealthChecker(").count - 1
            let allowed = text.contains("static func runEnvironment(") ? 1 : 0
            if calls > allowed { inheriting.append(file.lastPathComponent) }
        }
        #expect(inheriting.isEmpty, "use EnvironmentHealthChecker.runEnvironment(...) in \(inheriting.sorted())")
    }
}

// MARK: - SemanticCheck unit tests

@Suite("SemanticCheck evaluation")
struct SemanticCheckTests {
    @Test("stdoutNonEmpty passes for any non-whitespace content")
    func stdoutNonEmpty_passes() {
        #expect(SemanticCheck.stdoutNonEmpty.passes(stdout: "foo", stderr: "") == true)
        #expect(SemanticCheck.stdoutNonEmpty.passes(stdout: "  bar  \n", stderr: "") == true)
    }

    @Test("stdoutNonEmpty fails for empty / whitespace")
    func stdoutNonEmpty_fails() {
        #expect(SemanticCheck.stdoutNonEmpty.passes(stdout: "", stderr: "") == false)
        #expect(SemanticCheck.stdoutNonEmpty.passes(stdout: "   \n\t", stderr: "") == false)
    }

    @Test("stderrNoDaemonError catches the three well-known phrases")
    func stderrNoDaemonError_catchesPhrases() {
        #expect(SemanticCheck.stderrNoDaemonError.passes(
            stdout: "", stderr: "Cannot connect to the Docker daemon"
        ) == false)
        #expect(SemanticCheck.stderrNoDaemonError.passes(
            stdout: "", stderr: "The Docker daemon is not running"
        ) == false)
        #expect(SemanticCheck.stderrNoDaemonError.passes(
            stdout: "", stderr: "Is the docker daemon running?"
        ) == false)
    }

    @Test("stderrNoDaemonError passes on unrelated stderr")
    func stderrNoDaemonError_passes() {
        #expect(SemanticCheck.stderrNoDaemonError.passes(
            stdout: "24.0.7", stderr: ""
        ) == true)
        #expect(SemanticCheck.stderrNoDaemonError.passes(
            stdout: "", stderr: "warning: deprecated flag"
        ) == true)
    }
}

// MARK: - CLIPrerequisite

@Suite("CLIPrerequisite")
struct CLIPrerequisiteTests {

    @Test("Id is stable across identical specs")
    func id_stable() {
        let a = CLIPrerequisite(binary: "gcloud", displayName: "GCloud", purpose: "x")
        let b = CLIPrerequisite(binary: "gcloud", displayName: "GCloud (v2)", purpose: "y")
        #expect(a.id == b.id)  // id is derived from binary + livenessArgs, not display
    }

    @Test("Id distinguishes different liveness args")
    func id_distinguishesArgs() {
        let version = CLIPrerequisite(binary: "gcloud", displayName: "a", purpose: "a")
        let auth = CLIPrerequisite(
            binary: "gcloud",
            livenessArgs: ["auth", "list"],
            displayName: "b",
            purpose: "b"
        )
        #expect(version.id != auth.id)
    }

    @Test("Codable round-trip preserves all fields")
    func codable_roundTrip() throws {
        let original = CommonCLIPrerequisites.gcloud
        let encoded = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(CLIPrerequisite.self, from: encoded)
        #expect(decoded == original)
    }

    @Test("Common Claude prereq is defined with expected fields")
    func common_claude() {
        let p = CommonCLIPrerequisites.claude
        #expect(p.binary == "claude")
        #expect(p.livenessArgs == ["--version"])
        #expect(p.installURL != nil)
        #expect(!p.installHint.isEmpty)
    }
}
