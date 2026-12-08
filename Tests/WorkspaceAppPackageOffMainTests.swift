import Foundation
import Testing
import ASTRAModels
@testable import ASTRA

/// The import review and package library sheets froze the window because package validation
/// (file reads, checksums, JSONL scans) ran on the main actor. These tests pin that the sheets
/// now get the same results from entry points that do that work off the main actor.
@Suite("Workspace App package work off the main actor")
struct WorkspaceAppPackageOffMainTests {
    @Test("off-main import review matches the synchronous review")
    func offMainReviewMatchesSynchronousReview() async throws {
        let root = try WorkspaceAppPackageTests.temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let packageURL = try Self.seedPackage(named: "grocery-seed", in: root)

        let synchronous = WorkspaceAppPackageImportReviewer.review(packageURL: packageURL)
        var offMain = await WorkspaceAppPackageImportReviewer.reviewOffMain(packageURL: packageURL)
        offMain.id = synchronous.id

        #expect(offMain == synchronous)
        #expect(offMain.canInstall)
        #expect(offMain.packageName == synchronous.packageName)
        #expect(offMain.version == synchronous.version)
        #expect(offMain.storageTables.map(\.name) == ["items"])
        #expect(offMain.dependencyMappings.map(\.statusLabel) == synchronous.dependencyMappings.map(\.statusLabel))
        #expect(offMain.report.issues == synchronous.report.issues)
    }

    @Test("off-main install validation matches the synchronous validation")
    func offMainValidationMatchesSynchronousValidation() async throws {
        let root = try WorkspaceAppPackageTests.temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let packageURL = try Self.seedPackage(named: "grocery-seed", in: root)

        let synchronous = WorkspaceAppPackageService().validatePackage(at: packageURL)
        let offMain = await WorkspaceAppPackageImportReviewer.validateOffMain(packageURL: packageURL)

        #expect(offMain == synchronous)
        #expect(offMain.canInstall)
    }

    @Test("off-main library discovery matches synchronous discovery, blocked packages included")
    func offMainLibraryDiscoveryMatchesSynchronousDiscovery() async throws {
        let root = try WorkspaceAppPackageTests.temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try Self.seedPackage(named: "grocery-seed", in: root)
        let blockedURL = root.appendingPathComponent("oversized-text.astra-app", isDirectory: true)
        _ = try WorkspaceAppPackageService().exportPackage(
            manifest: WorkspaceAppPackageTests.groceryManifest(),
            to: blockedURL,
            packageID: "oversized-text"
        )
        try Data(String(repeating: "portable package note\n", count: 120_000).utf8)
            .write(to: blockedURL.appendingPathComponent("docs/README.md"), options: [.atomic])
        try WorkspaceAppPackageTests.rewriteChecksums(at: blockedURL)

        let synchronous = WorkspaceAppPackageLibraryService().discoverPackages(in: root)
        let offMain = await WorkspaceAppPackageLibraryService.discoverPackagesOffMain(in: root)

        #expect(offMain == synchronous)
        #expect(offMain.count == 2)
        #expect(offMain.map(\.canInstall).sorted { !$0 && $1 } == [false, true])
    }

    @Test("review, install validation and discovery run off the main thread")
    @MainActor
    func packageWorkRunsOffTheMainThread() async throws {
        let root = try WorkspaceAppPackageTests.temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let packageURL = try Self.seedPackage(named: "grocery-seed", in: root)
        let probe = MainThreadProbe()

        _ = await WorkspaceAppPackageImportReviewer.reviewOffMain(packageURL: packageURL) { url in
            probe.record("review")
            return WorkspaceAppPackageImportReviewer.review(packageURL: url)
        }
        _ = await WorkspaceAppPackageImportReviewer.validateOffMain(packageURL: packageURL) { url in
            probe.record("validate")
            return WorkspaceAppPackageService().validatePackage(at: url)
        }
        _ = await WorkspaceAppPackageLibraryService.discoverPackagesOffMain(in: root) { url in
            probe.record("discover")
            return WorkspaceAppPackageLibraryService().discoverPackages(in: url)
        }

        #expect(probe.calls == [
            MainThreadProbe.Call(label: "review", onMainThread: false),
            MainThreadProbe.Call(label: "validate", onMainThread: false),
            MainThreadProbe.Call(label: "discover", onMainThread: false),
        ])
    }

    @Test("package sheets never validate a package synchronously")
    func packageSheetsNeverValidateSynchronously() throws {
        let views = URL(filePath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appending(path: "Astra/Views")
        let review = try String(contentsOf: views.appending(path: "WorkspaceAppImportReviewView.swift"), encoding: .utf8)
        let library = try String(contentsOf: views.appending(path: "WorkspaceAppPackageLibraryView.swift"), encoding: .utf8)

        // Each of these runs full package validation on the calling actor.
        let synchronousCalls = [
            "WorkspaceAppPackageImportReviewer.review(",
            "validatePackage(",
            "discoverPackages(in:",
            #"importPackage(at: review.packageURL, into:"#,
        ]
        for call in synchronousCalls {
            #expect(!review.contains(call), "import review calls \(call)")
            #expect(!library.contains(call), "package library calls \(call)")
        }
        #expect(review.contains("WorkspaceAppPackageImportReviewer.reviewOffMain("))
        #expect(review.contains("WorkspaceAppPackageImportReviewer.validateOffMain("))
        #expect(review.contains("validatedBy: report"))
        #expect(library.contains("WorkspaceAppPackageLibraryService.discoverPackagesOffMain("))
        #expect(!library.contains(".onAppear { refresh() }"))
    }

    private static func seedPackage(named name: String, in root: URL) throws -> URL {
        let packageURL = root.appendingPathComponent("\(name).astra-app", isDirectory: true)
        let databaseURL = try WorkspaceAppPackageTests.groceryDatabase(in: root)
        _ = try WorkspaceAppPackageService().exportPackage(
            manifest: WorkspaceAppPackageTests.groceryManifest(),
            to: packageURL,
            packageID: name,
            version: "1.2.3",
            mode: .templatePlusSeedData,
            appStorageDatabaseURL: databaseURL
        )
        return packageURL
    }
}

private final class MainThreadProbe: @unchecked Sendable {
    struct Call: Equatable {
        let label: String
        let onMainThread: Bool
    }

    private let lock = NSLock()
    private var recorded: [Call] = []

    var calls: [Call] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    func record(_ label: String) {
        let onMainThread = pthread_main_np() != 0
        lock.lock()
        recorded.append(Call(label: label, onMainThread: onMainThread))
        lock.unlock()
    }
}
