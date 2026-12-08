import Foundation
import SwiftData
import Testing
import ASTRAModels
import ASTRAPersistence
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

    @Test("cancelling the caller cancels the off-main worker")
    func cancellingTheCallerCancelsTheWorker() async throws {
        let probe = CancellationProbe()
        let caller = Task {
            await WorkspaceAppPackageOffMainWork.run { () -> Bool in
                probe.markStarted()
                // Bounded by polls, not wall-clock: about 10 s at most if cancellation never arrives.
                for _ in 0..<10_000 {
                    if Task.isCancelled { return true }
                    usleep(1_000)
                }
                return false
            }
        }
        for _ in 0..<5_000 where !probe.started {
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        #expect(probe.started)
        caller.cancel()
        let workerSawCancellation = await caller.value
        #expect(workerSawCancellation)
    }

    @Test("library discovery stops between packages once its task is cancelled")
    func libraryDiscoveryStopsWhenCancelled() async throws {
        let root = try WorkspaceAppPackageTests.temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try Self.seedPackage(named: "grocery-seed", in: root)

        let cancelled = await Task.detached { () -> [WorkspaceAppPackageLibraryEntry] in
            withUnsafeCurrentTask { $0?.cancel() }
            return WorkspaceAppPackageLibraryService().discoverPackages(in: root)
        }.value
        let notCancelled = await Task.detached {
            WorkspaceAppPackageLibraryService().discoverPackages(in: root)
        }.value

        #expect(cancelled.isEmpty)
        #expect(notCancelled.count == 1)
    }

    @Test("a dismissed import sheet cancels its install and the library never mixes folders")
    func importSheetCancelsInstallAndLibraryResetsOnFolderChange() throws {
        let views = URL(filePath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appending(path: "Astra/Views")
        let review = try String(contentsOf: views.appending(path: "WorkspaceAppImportReviewView.swift"), encoding: .utf8)
        let library = try String(contentsOf: views.appending(path: "WorkspaceAppPackageLibraryView.swift"), encoding: .utf8)

        #expect(review.contains(".interactiveDismissDisabled(isInstalling)"))
        let disappear = try #require(review.range(of: ".onDisappear {"))
        let cancel = try #require(review.range(of: "installTask?.cancel()"))
        #expect(disappear.lowerBound < cancel.lowerBound)
        let guardCancelled = try #require(review.range(of: "guard !Task.isCancelled else { return }\n            do {"))
        let insert = try #require(review.range(of: "WorkspaceAppPackageService().importPackage("))
        #expect(guardCancelled.lowerBound < insert.lowerBound)

        #expect(library.contains("if loadedPath != path {"))
    }

    @Test("install can hand a late package-file failure back instead of re-validating on main")
    @MainActor
    func installHandsLateFileFailureBackForOffMainRevalidation() async throws {
        let root = try WorkspaceAppPackageTests.temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let packageURL = try Self.seedPackage(named: "grocery-seed", in: root)
        let report = await WorkspaceAppPackageImportReviewer.validateOffMain(packageURL: packageURL)
        #expect(report.canInstall)
        try FileManager.default.removeItem(at: packageURL.appendingPathComponent("storage/data/seed/items.jsonl"))

        let container = try ModelContainer(
            for: ASTRASchema.current,
            migrationPlan: ASTRAMigrationPlan.self,
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
        )
        let workspaceURL = root.appendingPathComponent("workspace", isDirectory: true)
        try FileManager.default.createDirectory(at: workspaceURL, withIntermediateDirectories: true)
        let workspace = Workspace(name: "Package Import", primaryPath: workspaceURL.path)
        container.mainContext.insert(workspace)

        #expect(throws: WorkspaceAppPackageChangedAfterValidation()) {
            _ = try WorkspaceAppPackageService().importPackage(
                at: packageURL,
                validatedBy: report,
                into: workspace,
                modelContext: container.mainContext,
                revalidatesLateFileFailure: false
            )
        }
        let fresh = await WorkspaceAppPackageImportReviewer.validateOffMain(packageURL: packageURL)
        #expect(!fresh.canInstall)
        #expect(fresh.blockers.contains { issue in
            issue.path == "/storage/data/exports.json"
                && issue.message == "Data export references a missing file."
        })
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
        #expect(review.contains("revalidatesLateFileFailure: false"))
        #expect(review.contains("catch is WorkspaceAppPackageChangedAfterValidation"))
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

private final class CancellationProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var didStart = false

    var started: Bool {
        lock.lock()
        defer { lock.unlock() }
        return didStart
    }

    func markStarted() {
        lock.lock()
        didStart = true
        lock.unlock()
    }
}
