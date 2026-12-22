import Foundation
import ASTRACore
@testable import ASTRA

/// Answers `docker compose config` with what Compose 5 printed for a fixture.
/// GitHub's macOS runners have no Docker, so the output was recorded once from
/// the real plugin into `Fixtures/ContainerProjects/recorded`, with the
/// project's folder written as `/fixture` and that folder's parent as
/// `/outside`.
final class RecordedCompose: BinaryRunner, @unchecked Sendable {
    private let lock = NSLock()
    private var _calls: [[String]] = []
    private var _environments: [[String: String]] = []
    private var _paths: [String] = []
    /// The first reading's answer. A test may change it.
    var structure: String
    private let withVariableFiles: String?
    /// What Compose prints beside its answer.
    var warnings = ""
    /// Compose's words when it cannot open a service's variable file.
    var variableFilesFailure: String?

    /// `name` is the recording's file name without `.json`. The reading that
    /// opens the services' variable files is beside it, when the fixture has
    /// one inside its folder.
    init(_ name: String, for project: ContainerProjectFixture) throws {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/ContainerProjects/recorded", isDirectory: true)
        func recording(_ file: String) throws -> String {
            try String(contentsOf: folder.appendingPathComponent(file), encoding: .utf8)
                .replacingOccurrences(of: "/fixture", with: project.path)
                .replacingOccurrences(of: "/outside", with: project.root.deletingLastPathComponent().path)
        }
        structure = try recording("\(name).json")
        withVariableFiles = try? recording("\(name).variable-files.json")
    }

    /// Whatever is asked, this is the answer.
    init(answer: String) {
        structure = answer
        withVariableFiles = nil
    }

    var calls: [[String]] { lock.withLock { _calls } }
    var environments: [[String: String]] { lock.withLock { _environments } }
    /// The program each call started.
    var paths: [String] { lock.withLock { _paths } }

    var reader: ComposeProjectReader {
        ComposeProjectReader(runner: self, runtime: {
            // As an app started from a shell would have it.
            DockerRuntimeResolver.resolution(executablePath: "/fake/docker", environment: [
                "PATH": "/usr/bin:/bin", "HOME": "/Users/me", "DOCKER_HOST": "unix:///fake.sock", "GITHUB_TOKEN": "a-secret"
            ])
        })
    }

    func run(path: String, args: [String], timeout: TimeInterval, environment: [String: String]?, stdin: Data?) async -> RunResult {
        await run(path: path, args: args, timeout: timeout, environment: environment)
    }

    func run(path: String, args: [String], timeout: TimeInterval, environment: [String: String]?) async -> RunResult {
        // What Docker is asked, without the sandbox it is asked in.
        let asked = args.firstIndex(of: "/fake/docker").map { Array(args[($0 + 1)...]) } ?? args
        lock.withLock { _calls.append(asked); _environments.append(environment ?? [:]); _paths.append(path) }
        if !args.contains("--no-env-resolution"), let variableFilesFailure {
            return RunResult(outcome: .exited(code: 1), stdout: "", stderr: variableFilesFailure)
        }
        let answer = args.contains("--no-env-resolution") ? structure : withVariableFiles ?? structure
        return RunResult(outcome: .exited(code: 0), stdout: answer, stderr: warnings)
    }
}

/// A Docker whose Compose plugin answers with these words and fails.
struct RefusingCompose: BinaryRunner {
    var words: String

    var reader: ComposeProjectReader {
        ComposeProjectReader(runner: self, runtime: {
            DockerRuntimeResolver.resolution(executablePath: "/fake/docker", environment: [:])
        })
    }

    func run(path: String, args: [String], timeout: TimeInterval, environment: [String: String]?, stdin: Data?) async -> RunResult {
        await run(path: path, args: args, timeout: timeout, environment: environment)
    }

    func run(path: String, args: [String], timeout: TimeInterval, environment: [String: String]?) async -> RunResult {
        RunResult(outcome: .exited(code: 1), stdout: "", stderr: words)
    }
}
