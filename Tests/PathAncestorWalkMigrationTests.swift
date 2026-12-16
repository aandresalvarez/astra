import Foundation
import Testing
import ASTRACore
@testable import ASTRA
@testable import ASTRAPersistence

/// Four walks toward `/` ended only because of what their callers sent or
/// what Foundation answered. Each test sends the input that kept the earlier
/// loop running: before the change it does not fail an expectation, it never
/// returns, so the time limit is what reports it.
@Suite("Ancestor walk migrations")
struct PathAncestorWalkMigrationTests {
    @Test("An artifact's folders are found whether or not the package URL ends in a slash",
          .timeLimit(.minutes(1)))
    func artifactFoldersIgnoreTheTrailingSlash() throws {
        let path = "/tmp/astra-missing-package-\(UUID().uuidString)"
        let plain = URL(fileURLWithPath: path, isDirectory: false)
        let directory = URL(fileURLWithPath: path, isDirectory: true)
        // The two URLs name one folder and are not equal, which is what the
        // earlier walk compared on every step.
        #expect(plain != directory)
        #expect(plain.path == directory.path)

        for package in [plain, directory] {
            let nested = package.appendingPathComponent("logs/tasks/run.jsonl")
            #expect(try FeedbackEvidenceBuilder.artifactDirectories(of: nested.path, inPackage: package.path)
                == ["\(path)/logs/tasks", "\(path)/logs"])
            let direct = package.appendingPathComponent("report.json")
            #expect(try FeedbackEvidenceBuilder.artifactDirectories(of: direct.path, inPackage: package.path).isEmpty)
        }
    }

    @Test("An artifact outside the package is refused, not walked to the root",
          .timeLimit(.minutes(1)))
    func artifactOutsideThePackageIsRefused() {
        for outside in ["/tmp/elsewhere/run.jsonl", "/tmp/package-sibling/run.jsonl", "relative/run.jsonl"] {
            #expect(throws: FeedbackEvidenceBuildError.unsafeDestination(outside)) {
                try FeedbackEvidenceBuilder.artifactDirectories(of: outside, inPackage: "/tmp/package")
            }
        }
        #expect(throws: FeedbackEvidenceBuildError.self) {
            try FeedbackEvidenceBuilder.artifactDirectories(of: "/tmp/package/run.jsonl", inPackage: "package")
        }
    }

    @Test("A relative provider home with a missing parent is reported, not walked forever",
          .enabled(if: getuid() != 0), .timeLimit(.minutes(1)))
    func relativeProviderHomeWithMissingParent() {
        // Relative on purpose: its parent chain ends at the empty string,
        // whose parent is the empty string again.
        let missing = "astra-missing-\(UUID().uuidString)"
        let request = RuntimeHomeAccessRequest(
            runtime: .claudeCode,
            policy: RuntimeHomeAccessPolicy(roots: [.init(fallback: ".provider")]),
            environment: [:],
            workingDirectory: missing,
            userHome: "home"
        )
        let check = RuntimeHomeAccessService.inspect(request)
        #expect(check?.state == .blocked)
        #expect(check?.detail.contains("has an inaccessible parent") == true)
    }

    @Test("A missing provider home under an existing folder can still be created")
    func absoluteProviderHomeWithMissingParents() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("astra-home-walk-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let request = RuntimeHomeAccessRequest(
            runtime: .claudeCode,
            policy: RuntimeHomeAccessPolicy(roots: [.init(fallback: "one/two/.provider")]),
            environment: [:],
            workingDirectory: base.path,
            userHome: base.path
        )
        // Three missing levels, then a writable folder: nothing blocks it.
        #expect(RuntimeHomeAccessService.inspect(request)?.state != .blocked)
    }

    @Test("Looking for a nested checkout ends at the root when the repository path is empty",
          .timeLimit(.minutes(1)))
    func nestedCheckoutLookupEndsForAnEmptyRepository() {
        var visited: [String] = []
        let crosses = TaskWorkspaceAccess.crossesGitRoot("/a/b/c", below: "") { path in
            visited.append(path)
            return false
        }
        #expect(!crosses)
        #expect(visited == ["/a/b/c/.git", "/a/b/.git", "/a/.git", "/.git"])
    }

    @Test("Looking for a nested checkout reads only the folders below the repository")
    func nestedCheckoutLookupStopsAtTheRepository() {
        var visited: [String] = []
        let crosses = TaskWorkspaceAccess.crossesGitRoot("/repo/vendor/lib/src", below: "/repo") { path in
            visited.append(path)
            return false
        }
        #expect(!crosses)
        #expect(visited == ["/repo/vendor/lib/src/.git", "/repo/vendor/lib/.git", "/repo/vendor/.git"])

        visited = []
        _ = TaskWorkspaceAccess.crossesGitRoot("/repo", below: "/repo") { path in
            visited.append(path)
            return false
        }
        #expect(visited.isEmpty)
    }

    @Test("A workspace outside every Git checkout is left alone", .timeLimit(.minutes(1)))
    func workspaceOutsideEveryCheckout() throws {
        let workspace = FileManager.default.temporaryDirectory
            .appendingPathComponent("astra-exclude-walk-\(UUID().uuidString)/nested/workspace", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(
                at: workspace.deletingLastPathComponent().deletingLastPathComponent()
            )
        }
        // Nothing above a temporary folder is a checkout; if this machine
        // has one there, the walk has something to find and proves nothing.
        let standardized = workspace.standardizedFileURL.path
        try #require(FilePathForm.ancestors(of: standardized).allSatisfy {
            !FileManager.default.fileExists(atPath: ($0 as NSString).appendingPathComponent(".git"))
        })

        try WorkspaceGeneratedStateExcluder.ensureExcluded(workspacePath: workspace.path)

        #expect(try FileManager.default.contentsOfDirectory(atPath: workspace.path).isEmpty)
    }
}
