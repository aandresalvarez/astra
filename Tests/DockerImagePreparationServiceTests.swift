import Foundation
import Testing
import ASTRACore
@testable import ASTRA

/// `Run in a container…` takes an image name. ASTRA has to turn that name
/// into an image that is on this Mac and can run a shell, or say why not.
struct DockerImagePreparationServiceTests {
    static let localContext = RunResult.exited(
        code: 0, stdout: "colima\tunix:///Users/me/.colima/default/docker.sock\n", stderr: ""
    )
    static let notLoaded = RunResult.exited(code: 1, stdout: "", stderr: "Error response from daemon: No such image: x")
    static let ok = RunResult.exited(code: 0, stdout: "", stderr: "")

    private func service(_ runner: PreparationDockerRunner, downloadTimeout: TimeInterval = 600) -> DockerImagePreparationService {
        DockerImagePreparationService(
            runner: runner,
            environment: [:],
            downloadTimeout: downloadTimeout,
            resolveDockerRuntime: {
                DockerRuntimeResolver.resolution(executablePath: "/opt/homebrew/bin/docker", environment: $0)
            }
        )
    }

    @Test("An image already on this Mac is checked for a shell and not downloaded again")
    func loadedImageIsNotDownloaded() async throws {
        let runner = PreparationDockerRunner(results: [
            Self.localContext,
            .exited(code: 0, stdout: "sha256:abc\n", stderr: ""),
            Self.ok
        ])

        let summary = try await service(runner).prepareImage("  python:3.12 ").get()

        #expect(summary == DockerImagePreparationSummary(image: "python:3.12", imageID: "sha256:abc", downloaded: false))
        #expect(await runner.recordedArguments() == [
            DockerContextProbe.arguments,
            ["image", "inspect", "--format", "{{.Id}}", "python:3.12"],
            DockerImagePreparationService.shellCheckArguments(image: "python:3.12")
        ])
    }

    @Test("An image this Mac does not have is downloaded, then checked")
    func missingImageIsDownloaded() async throws {
        let runner = PreparationDockerRunner(results: [
            Self.localContext,
            Self.notLoaded,
            Self.ok,
            .exited(code: 0, stdout: "sha256:def\n", stderr: ""),
            Self.ok
        ])

        let summary = try await service(runner, downloadTimeout: 77).prepareImage("ghcr.io/org/tool:1.4").get()

        #expect(summary == DockerImagePreparationSummary(image: "ghcr.io/org/tool:1.4", imageID: "sha256:def", downloaded: true))
        let calls = await runner.recordedCalls()
        #expect(calls.map(\.args) == [
            DockerContextProbe.arguments,
            ["image", "inspect", "--format", "{{.Id}}", "ghcr.io/org/tool:1.4"],
            ["pull", "ghcr.io/org/tool:1.4"],
            ["image", "inspect", "--format", "{{.Id}}", "ghcr.io/org/tool:1.4"],
            DockerImagePreparationService.shellCheckArguments(image: "ghcr.io/org/tool:1.4")
        ])
        #expect(calls[2].timeout == 77)
    }

    @Test("The shell check cannot download, reach the network, or run the image's own program")
    func shellCheckIsContained() {
        let arguments = DockerImagePreparationService.shellCheckArguments(image: "python:3.12")

        #expect(arguments == [
            "run", "--rm", "--pull", "never", "--network", "none", "--entrypoint", "sh", "python:3.12", "-c", "exit 0"
        ])
        #expect(!arguments.contains("--volume"))
        #expect(!arguments.contains("--privileged"))
    }

    @Test("A name Docker would not accept is refused before Docker runs")
    func invalidReferenceRunsNothing() async {
        let runner = PreparationDockerRunner(results: [])

        for reference in ["", "--privileged", "python 3.12", "https://example.com/image", "a/../b"] {
            let result = await service(runner).prepareImage(reference)
            guard case .failure(.invalidReference) = result else {
                Issue.record("expected \(reference) to be refused, got \(result)")
                continue
            }
        }
        #expect(await runner.recordedArguments().isEmpty)
    }

    @Test("A refused download says so and points a private image at docker login")
    func deniedDownloadExplainsSignIn() async {
        let runner = PreparationDockerRunner(results: [
            Self.localContext,
            Self.notLoaded,
            .exited(
                code: 1,
                stdout: "",
                stderr: "Using default tag: latest\nError response from daemon: pull access denied for org/private, repository does not exist or may require 'docker login'\n"
            )
        ])

        let result = await service(runner).prepareImage("org/private")

        guard case .failure(let error) = result, case .downloadFailed(let image, let detail) = error else {
            Issue.record("expected a download failure, got \(result)")
            return
        }
        #expect(image == "org/private")
        #expect(detail.contains("pull access denied"))
        #expect(error.localizedDescription.contains("docker login"))
        #expect(await runner.recordedArguments().last == ["pull", "org/private"])
    }

    @Test("A lookup that failed for another reason downloads nothing over an image that may be here")
    func failedLookupDownloadsNothing() async {
        let runner = PreparationDockerRunner(results: [
            Self.localContext,
            .exited(code: 1, stdout: "", stderr: "Error response from daemon: open /var/lib/docker/image: input/output error")
        ])

        let result = await service(runner).prepareImage("team/tool:dev")

        guard case .failure(.unavailable) = result else {
            Issue.record("expected the lookup's own reason, got \(result)")
            return
        }
        #expect(await runner.recordedArguments().contains { $0.first == "pull" } == false)
    }

    @Test("An image with no shell is reported as that, in words a person can act on")
    func imageWithoutShellIsReported() async {
        let runner = PreparationDockerRunner(results: [
            Self.localContext,
            .exited(code: 0, stdout: "sha256:abc\n", stderr: ""),
            .exited(
                code: 127,
                stdout: "",
                stderr: "docker: Error response from daemon: failed to create task for container: failed to create shim task: OCI runtime create failed: runc create failed: unable to start container process: error during container init: exec: \"sh\": executable file not found in $PATH: unknown.\n"
            )
        ])

        let result = await service(runner).prepareImage("gcr.io/distroless/static-debian12")

        #expect(result == .failure(.noShell("gcr.io/distroless/static-debian12")))
        #expect(DockerImagePreparationError.noShell("x").localizedDescription.contains("no shell"))
    }

    @Test("A start failure quotes Docker's reason, not its pointer to the help text")
    func startFailureQuotesTheReason() async {
        let runner = PreparationDockerRunner(results: [
            Self.localContext,
            .exited(code: 0, stdout: "sha256:abc\n", stderr: ""),
            .exited(
                code: 125,
                stdout: "",
                stderr: "docker: Error response from daemon: no matching manifest for linux/arm64\n\nRun 'docker run --help' for more information\n"
            )
        ])

        let result = await service(runner).prepareImage("org/amd64-only:1")

        #expect(result == .failure(.checkFailed(
            image: "org/amd64-only:1",
            detail: "docker: Error response from daemon: no matching manifest for linux/arm64"
        )))
    }

    @Test("When Docker does not answer about an image, ASTRA says so instead of downloading")
    func unansweredLookupIsNotAMissingImage() async {
        let runner = PreparationDockerRunner(results: [Self.localContext, .timedOut(stdout: "", stderr: "")])

        let result = await service(runner).prepareImage("local-only:1")

        #expect(result == .failure(.unavailable("it did not answer in time.")))
        #expect(await runner.recordedArguments().contains { $0.first == "pull" } == false)
    }

    @Test("A Docker on another machine is refused before anything is downloaded")
    func remoteDockerIsRefused() async {
        let runner = PreparationDockerRunner(results: [
            .exited(code: 0, stdout: "build-box\tssh://dev@build.example.com\n", stderr: "")
        ])

        let result = await service(runner).prepareImage("python:3.12")

        guard case .failure(.unsafeRemoteContext) = result else {
            Issue.record("expected a remote refusal, got \(result)")
            return
        }
        #expect(await runner.recordedArguments() == [DockerContextProbe.arguments])
    }

    @Test("Docker not running, missing, or slow each get their own answer")
    func unavailableDockerIsDistinguished() async {
        let stopped = PreparationDockerRunner(results: [
            .exited(code: 1, stdout: "", stderr: "Cannot connect to the Docker daemon at unix:///var/run/docker.sock. Is the docker daemon running?")
        ])
        guard case .failure(.unavailable) = await service(stopped).prepareImage("python:3.12") else {
            Issue.record("expected Docker to be reported unavailable")
            return
        }

        let missing = DockerImagePreparationService(
            runner: PreparationDockerRunner(results: []), environment: [:], resolveDockerRuntime: { _ in nil }
        )
        #expect(await missing.prepareImage("python:3.12") == .failure(.cliMissing))

        let slow = PreparationDockerRunner(results: [Self.localContext, Self.notLoaded, .timedOut(stdout: "", stderr: "")])
        #expect(await service(slow).prepareImage("python:3.12") == .failure(.timedOut("python:3.12")))
    }

    @Test("Cancelling while another operation holds the image returns at once, runs nothing, and leaves the lock usable")
    func cancelledWaitStartsNothing() async {
        let image = "astra-lock-test:\(UUID().uuidString.lowercased())"
        let key = DockerImageReference.canonicalName(for: image)
        let lock = DockerImageBuildLock.shared
        let (gate, open) = AsyncStream<Void>.makeStream()
        let (held, isHeld) = AsyncStream<Void>.makeStream()
        let holder = Task {
            await lock.withLock(image: key) {
                isHeld.finish()
                for await _ in gate {}
            }
        }
        for await _ in held {}
        let runner = PreparationDockerRunner(results: [])
        let service = service(runner)
        let waiting = Task { await service.prepareImage(image) }
        while await lock.waiterCountForTesting(image: key) == 0 { await Task.yield() }

        waiting.cancel()

        #expect(await waiting.value == .failure(.cancelled))
        #expect(await runner.recordedCalls().isEmpty)
        open.finish()
        _ = await holder.value
        #expect(await lock.withLock(image: key) { true } == true)
    }
}

private actor PreparationDockerRunner: BinaryRunner {
    struct Call: Equatable {
        var args: [String]
        var timeout: TimeInterval
    }

    private var results: [RunResult]
    private var calls: [Call] = []

    init(results: [RunResult]) {
        self.results = results
    }

    func recordedCalls() -> [Call] { calls }
    func recordedArguments() -> [[String]] { calls.map(\.args) }

    nonisolated func run(
        path: String,
        args: [String],
        timeout: TimeInterval,
        environment: [String: String]?
    ) async -> RunResult {
        await next(Call(args: args, timeout: timeout))
    }

    private func next(_ call: Call) -> RunResult {
        calls.append(call)
        guard !results.isEmpty else {
            return .exited(code: 127, stdout: "", stderr: "no docker runner result configured")
        }
        return results.removeFirst()
    }
}
