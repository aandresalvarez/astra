import Foundation
import Testing
import ASTRACore
@testable import ASTRA

private final class InstallerFakeFileManager: FileManager {
    var existingFilePaths: Set<String> = []
    var directoryPaths: Set<String> = []
    var writableDirectoryPaths: Set<String> = []

    override func fileExists(atPath path: String) -> Bool {
        existingFilePaths.contains(path) || directoryPaths.contains(path)
    }

    override func fileExists(atPath path: String, isDirectory: UnsafeMutablePointer<ObjCBool>?) -> Bool {
        let isDir = directoryPaths.contains(path)
        isDirectory?.pointee = ObjCBool(isDir)
        return isDir || existingFilePaths.contains(path)
    }

    override func isWritableFile(atPath path: String) -> Bool {
        writableDirectoryPaths.contains(path)
    }
}

@Suite("Guided Application Installation")
struct ApplicationsFolderMoverTests {
    private let systemApplications = URL(fileURLWithPath: "/Applications")
    private let userApplications = URL(fileURLWithPath: "/Users/test/Applications")
    private let source = URL(fileURLWithPath: "/Volumes/ASTRA/Install ASTRA.app")
    private let metadata = ApplicationBundleMetadata(
        displayName: "ASTRA",
        version: "0.1.29",
        bundleIdentifier: "com.coral.ASTRA"
    )

    private func writableEmptyFileManager() -> InstallerFakeFileManager {
        let fileManager = InstallerFakeFileManager()
        fileManager.directoryPaths = ["/Applications", "/Users/test", "/Users/test/Applications"]
        fileManager.writableDirectoryPaths = ["/Applications", "/Users/test", "/Users/test/Applications"]
        return fileManager
    }

    @Test("development channel never presents the installer")
    func developmentChannelNeverPresentsInstaller() {
        let decision = ApplicationInstallationPlanner.decide(
            channel: .development,
            currentBundleURL: source,
            sourceMetadata: metadata,
            applicationsDirectories: [systemApplications, userApplications],
            fileManager: writableEmptyFileManager()
        )

        #expect(decision == .doNothing)
    }

    @Test("a production disk-image launch is installer-only before persistent startup")
    func diskImageLaunchRequiresInstallerOnlyMode() {
        #expect(ApplicationInstallationPlanner.requiresInstallation(
            channel: .production,
            currentBundleURL: source,
            applicationsDirectories: [systemApplications, userApplications]
        ))
        #expect(!ApplicationInstallationPlanner.requiresInstallation(
            channel: .production,
            currentBundleURL: URL(fileURLWithPath: "/Applications/ASTRA.app"),
            applicationsDirectories: [systemApplications, userApplications]
        ))
    }

    @Test("an application already running from Applications skips installation")
    func installedApplicationDoesNothing() {
        let decision = ApplicationInstallationPlanner.decide(
            channel: .production,
            currentBundleURL: URL(fileURLWithPath: "/Applications/ASTRA.app"),
            sourceMetadata: metadata,
            applicationsDirectories: [systemApplications, userApplications],
            fileManager: writableEmptyFileManager()
        )

        #expect(decision == .doNothing)
    }

    @Test("a first install chooses the system Applications folder")
    func firstInstallChoosesSystemApplications() {
        let decision = ApplicationInstallationPlanner.decide(
            channel: .production,
            currentBundleURL: source,
            sourceMetadata: metadata,
            applicationsDirectories: [systemApplications, userApplications],
            fileManager: writableEmptyFileManager()
        )

        guard case .present(let plan) = decision else {
            Issue.record("Expected an installation plan")
            return
        }
        #expect(plan.destination.path == "/Applications/ASTRA.app")
        #expect(plan.replacesExistingCopy == false)
        #expect(plan.existingVersion == nil)
        #expect(!plan.createsDestinationDirectory)
    }

    @Test("an existing system copy becomes an explicit replacement instead of a second user-level install")
    func existingCopyBecomesReplacementPlan() {
        let fileManager = writableEmptyFileManager()
        fileManager.existingFilePaths.insert("/Applications/ASTRA.app")

        let decision = ApplicationInstallationPlanner.decide(
            channel: .production,
            currentBundleURL: source,
            sourceMetadata: metadata,
            applicationsDirectories: [systemApplications, userApplications],
            fileManager: fileManager,
            metadataReader: { url in
                guard url.path == "/Applications/ASTRA.app" else { return nil }
                return ApplicationBundleMetadata(
                    displayName: "ASTRA",
                    version: "0.1.28",
                    bundleIdentifier: "com.coral.ASTRA"
                )
            }
        )

        guard case .present(let plan) = decision else {
            Issue.record("Expected a replacement plan")
            return
        }
        #expect(plan.destination.path == "/Applications/ASTRA.app")
        #expect(plan.replacesExistingCopy)
        #expect(plan.existingVersion == "0.1.28")
    }

    @Test("a standard user falls back to their writable Applications folder")
    func nonWritableSystemApplicationsFallsBackToUserApplications() {
        let fileManager = writableEmptyFileManager()
        fileManager.writableDirectoryPaths.remove("/Applications")

        let decision = ApplicationInstallationPlanner.decide(
            channel: .production,
            currentBundleURL: source,
            sourceMetadata: metadata,
            applicationsDirectories: [systemApplications, userApplications],
            fileManager: fileManager
        )

        guard case .present(let plan) = decision else {
            Issue.record("Expected a user Applications installation plan")
            return
        }
        #expect(plan.destination.path == "/Users/test/Applications/ASTRA.app")
    }

    @Test("an unwritable existing system copy falls back to a user installation")
    func nonWritableExistingSystemCopyFallsBackToUserApplications() {
        let fileManager = writableEmptyFileManager()
        fileManager.existingFilePaths.insert("/Applications/ASTRA.app")
        fileManager.writableDirectoryPaths.remove("/Applications")

        let decision = ApplicationInstallationPlanner.decide(
            channel: .production,
            currentBundleURL: source,
            sourceMetadata: metadata,
            applicationsDirectories: [systemApplications, userApplications],
            fileManager: fileManager,
            metadataReader: { _ in
                ApplicationBundleMetadata(
                    displayName: "ASTRA",
                    version: "0.1.28",
                    bundleIdentifier: "com.coral.ASTRA"
                )
            }
        )

        guard case .present(let plan) = decision else {
            Issue.record("Expected a user Applications installation plan")
            return
        }
        #expect(plan.destination.path == "/Users/test/Applications/ASTRA.app")
        #expect(!plan.replacesExistingCopy)
    }

    @Test("an application with a different identity is never selected for replacement")
    func foreignSystemApplicationFallsBackToUserApplications() {
        let fileManager = writableEmptyFileManager()
        fileManager.existingFilePaths.insert("/Applications/ASTRA.app")

        let decision = ApplicationInstallationPlanner.decide(
            channel: .production,
            currentBundleURL: source,
            sourceMetadata: metadata,
            applicationsDirectories: [systemApplications, userApplications],
            fileManager: fileManager,
            metadataReader: { _ in
                ApplicationBundleMetadata(
                    displayName: "Not ASTRA",
                    version: "9.9.9",
                    bundleIdentifier: "example.foreign"
                )
            }
        )

        guard case .present(let plan) = decision else {
            Issue.record("Expected a safe user Applications fallback")
            return
        }
        #expect(plan.destination.path == "/Users/test/Applications/ASTRA.app")
        #expect(!plan.replacesExistingCopy)
    }

    @Test("a missing user Applications directory is planned for creation")
    func missingUserApplicationsDirectoryCanBeCreated() {
        let fileManager = writableEmptyFileManager()
        fileManager.directoryPaths.remove("/Users/test/Applications")
        fileManager.writableDirectoryPaths.remove("/Users/test/Applications")
        fileManager.writableDirectoryPaths.remove("/Applications")

        let decision = ApplicationInstallationPlanner.decide(
            channel: .production,
            currentBundleURL: source,
            sourceMetadata: metadata,
            applicationsDirectories: [systemApplications, userApplications],
            creatableApplicationsDirectories: [userApplications],
            fileManager: fileManager
        )

        guard case .present(let plan) = decision else {
            Issue.record("Expected a creatable user Applications installation plan")
            return
        }
        #expect(plan.destination.path == "/Users/test/Applications/ASTRA.app")
        #expect(plan.createsDestinationDirectory)
    }

    @Test("no writable Applications directory is surfaced as unavailable")
    func noWritableDestinationIsUnavailable() {
        let fileManager = writableEmptyFileManager()
        fileManager.writableDirectoryPaths = []

        let decision = ApplicationInstallationPlanner.decide(
            channel: .production,
            currentBundleURL: source,
            sourceMetadata: metadata,
            applicationsDirectories: [systemApplications, userApplications],
            fileManager: fileManager
        )

        #expect(decision == .unavailable)
    }

    @Test("replacement presentation states the versions before the user acts")
    func replacementPresentationIsExplicit() {
        let plan = ApplicationInstallationPlan(
            source: source,
            destination: URL(fileURLWithPath: "/Applications/ASTRA.app"),
            sourceMetadata: metadata,
            replacesExistingCopy: true,
            existingVersion: "0.1.28",
            createsDestinationDirectory: false
        )

        let presentation = ApplicationInstallerPresentation(plan: plan)

        #expect(presentation.title == "Install ASTRA")
        #expect(presentation.statusTitle == "Existing copy found")
        #expect(presentation.statusDetail == "Version 0.1.28 will be replaced by 0.1.29.")
        #expect(presentation.statusSystemImageName == "doc.on.doc")
        #expect(presentation.primaryActionTitle == "Install and Open ASTRA")
    }

    @Test("first-install presentation uses its explicit status icon and omits replacement audit data")
    func firstInstallPresentationAndAuditAreUnambiguous() {
        let plan = ApplicationInstallationPlan(
            source: source,
            destination: URL(fileURLWithPath: "/Applications/ASTRA.app"),
            sourceMetadata: metadata,
            replacesExistingCopy: false,
            existingVersion: nil,
            createsDestinationDirectory: false
        )

        let presentation = ApplicationInstallerPresentation(plan: plan)
        let auditFields = ApplicationInstallationAuditFields.presented(plan: plan)

        #expect(presentation.statusSystemImageName == "folder.badge.plus")
        #expect(auditFields["existing_version"] == nil)
        #expect(auditFields["replaces_existing"] == "false")
    }

    @Test("installer-only launch takes precedence over every normal scene root")
    func installerLaunchNeverConstructsNormalContent() {
        #expect(ApplicationLaunchRoot.resolve(isInstallerOnlyLaunch: true, hasStartupBlocker: false) == .installerPlaceholder)
        #expect(ApplicationLaunchRoot.resolve(isInstallerOnlyLaunch: true, hasStartupBlocker: true) == .installerPlaceholder)
        #expect(ApplicationLaunchRoot.resolve(isInstallerOnlyLaunch: false, hasStartupBlocker: true) == .startupBlocked)
        #expect(ApplicationLaunchRoot.resolve(isInstallerOnlyLaunch: false, hasStartupBlocker: false) == .main)
    }

    @Test("the installer window cannot close while the application copy is in progress")
    func installationCannotBeInterruptedByClosingTheWindow() {
        #expect(ApplicationInstallerModalClosePolicy.allowsClose(phase: .ready))
        #expect(!ApplicationInstallerModalClosePolicy.allowsClose(phase: .installing))
        #expect(ApplicationInstallerModalClosePolicy.allowsClose(phase: .completed))
        #expect(ApplicationInstallerModalClosePolicy.allowsClose(phase: .failed("copy failed")))
    }

    @Test("the installer copies and verifies a new application bundle")
    func installsNewBundle() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("Install ASTRA.app", isDirectory: true)
        let destination = root.appendingPathComponent("Applications/ASTRA.app", isDirectory: true)
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try writeApplication(at: source, version: "0.1.29", marker: "new")
        let metadata = try ApplicationBundleMetadata.read(from: source)
        let plan = ApplicationInstallationPlan(
            source: source,
            destination: destination,
            sourceMetadata: metadata,
            replacesExistingCopy: false,
            existingVersion: nil,
            createsDestinationDirectory: false
        )

        try ApplicationInstallationService.install(plan, stagingIdentifier: "new-install")

        #expect(try ApplicationBundleMetadata.read(from: destination).version == "0.1.29")
        #expect(try marker(at: destination) == "new")
    }

    @Test("replacement removes the stale bundle and leaves the verified new version")
    func replacesExistingBundle() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("Install ASTRA.app", isDirectory: true)
        let destination = root.appendingPathComponent("Applications/ASTRA.app", isDirectory: true)
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try writeApplication(at: source, version: "0.1.29", marker: "new")
        try writeApplication(at: destination, version: "0.1.28", marker: "old")
        let metadata = try ApplicationBundleMetadata.read(from: source)
        let plan = ApplicationInstallationPlan(
            source: source,
            destination: destination,
            sourceMetadata: metadata,
            replacesExistingCopy: true,
            existingVersion: "0.1.28",
            createsDestinationDirectory: false
        )

        try ApplicationInstallationService.install(plan, stagingIdentifier: "replacement")

        #expect(try ApplicationBundleMetadata.read(from: destination).version == "0.1.29")
        #expect(try marker(at: destination) == "new")
    }

    @Test("a failed source validation leaves the existing installed copy untouched")
    func failurePreservesExistingBundle() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("Missing ASTRA.app", isDirectory: true)
        let destination = root.appendingPathComponent("Applications/ASTRA.app", isDirectory: true)
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try writeApplication(at: destination, version: "0.1.28", marker: "old")
        let plan = ApplicationInstallationPlan(
            source: source,
            destination: destination,
            sourceMetadata: metadata,
            replacesExistingCopy: true,
            existingVersion: "0.1.28",
            createsDestinationDirectory: false
        )

        #expect(throws: (any Error).self) {
            try ApplicationInstallationService.install(plan, stagingIdentifier: "failed")
        }
        #expect(try ApplicationBundleMetadata.read(from: destination).version == "0.1.28")
        #expect(try marker(at: destination) == "old")
    }

    @Test("installation creates a planned user Applications directory")
    func installationCreatesMissingDestinationDirectory() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("Install ASTRA.app", isDirectory: true)
        let destination = root.appendingPathComponent("User/Applications/ASTRA.app", isDirectory: true)
        try writeApplication(at: source, version: "0.1.29", marker: "new")
        let metadata = try ApplicationBundleMetadata.read(from: source)
        let plan = ApplicationInstallationPlan(
            source: source,
            destination: destination,
            sourceMetadata: metadata,
            replacesExistingCopy: false,
            existingVersion: nil,
            createsDestinationDirectory: true
        )

        try ApplicationInstallationService.install(plan, stagingIdentifier: "create-user-applications")

        #expect(FileManager.default.fileExists(atPath: destination.path))
        #expect(try marker(at: destination) == "new")
    }

    @Test("installation revalidates identity before replacing an occupied destination")
    func installationRefusesToReplaceForeignApplication() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("Install ASTRA.app", isDirectory: true)
        let destination = root.appendingPathComponent("Applications/ASTRA.app", isDirectory: true)
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try writeApplication(at: source, version: "0.1.29", marker: "new")
        try writeApplication(
            at: destination,
            version: "9.9.9",
            marker: "foreign",
            bundleIdentifier: "example.foreign"
        )
        let metadata = try ApplicationBundleMetadata.read(from: source)
        let plan = ApplicationInstallationPlan(
            source: source,
            destination: destination,
            sourceMetadata: metadata,
            replacesExistingCopy: true,
            existingVersion: "9.9.9",
            createsDestinationDirectory: false
        )

        do {
            try ApplicationInstallationService.install(plan, stagingIdentifier: "foreign-replacement")
            Issue.record("Expected the foreign application replacement to be rejected")
        } catch ApplicationInstallationError.destinationContainsDifferentApplication(let url) {
            #expect(url.standardizedFileURL == destination.standardizedFileURL)
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
        #expect(try marker(at: destination) == "foreign")
    }

    @Test("a downloaded copy of the running code is installed without the download mark")
    func installReleasesQuarantineFromVerifiedCopy() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let (plan, destination) = try quarantinedInstallPlan(in: root)
        var checked: [String] = []

        let outcome = try ApplicationInstallationService.install(plan, stagingIdentifier: "verified") { staged in
            ApplicationQuarantine.release(in: staged) { url in
                checked.append(url.lastPathComponent)
                return true
            }
        }

        #expect(outcome == .released(itemCount: 4))
        #expect(checked == [".ASTRA.app.installing-verified"])
        #expect(ApplicationQuarantine.quarantinedItems(in: destination).isEmpty)
        #expect(try marker(at: destination) == "downloaded")
        // The source on the disk image is left as macOS marked it.
        #expect(ApplicationQuarantine.isQuarantined(plan.source.path))
    }

    @Test("replacing an installed copy that still carries the mark leaves no mark behind")
    func replacingQuarantinedInstallationReleasesTheMark() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let (downloaded, destination) = try quarantinedInstallPlan(in: root)
        // The copy a looping 0.1.35 install left behind, still quarantined.
        try writeApplication(at: destination, version: "0.1.35", marker: "stuck")
        try markQuarantined(destination)
        #expect(ApplicationQuarantine.quarantinedItems(in: destination).count == 4)
        let plan = ApplicationInstallationPlan(
            source: downloaded.source,
            destination: destination,
            sourceMetadata: downloaded.sourceMetadata,
            replacesExistingCopy: true,
            existingVersion: "0.1.35",
            createsDestinationDirectory: false
        )

        let outcome = try ApplicationInstallationService.install(plan, stagingIdentifier: "replace") { staged in
            ApplicationQuarantine.release(in: staged) { _ in true }
        }

        #expect(outcome == .released(itemCount: 4))
        #expect(try marker(at: destination) == "downloaded")
        #expect(ApplicationQuarantine.quarantinedItems(in: destination).isEmpty)
    }

    @Test("a read-only item loses its mark and keeps its permissions")
    func readOnlyItemLosesItsMark() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let bundle = root.appendingPathComponent("ASTRA.app", isDirectory: true)
        try writeApplication(at: bundle, version: "0.1.36", marker: "read-only")
        try markQuarantined(bundle)
        let info = bundle.appendingPathComponent("Contents/Info.plist")
        try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: info.path)
        // Without write access the mark can't be removed directly.
        #expect(removexattr(info.path, ApplicationQuarantine.attributeName, XATTR_NOFOLLOW) != 0)

        #expect(ApplicationQuarantine.release(in: bundle) { _ in true } == .released(itemCount: 4))
        #expect(ApplicationQuarantine.quarantinedItems(in: bundle).isEmpty)
        let permissions = try FileManager.default.attributesOfItem(atPath: info.path)[.posixPermissions] as? Int
        #expect(permissions == 0o444)
    }

    @Test("a mark that can't be removed stops the install before anything is replaced")
    func unclearedMarkStopsTheInstall() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let (plan, destination) = try quarantinedInstallPlan(in: root)

        #expect(throws: ApplicationInstallationError.self) {
            try ApplicationInstallationService.install(plan, stagingIdentifier: "stuck") { staged in
                ApplicationQuarantine.release(in: staged, matchesRunningCode: { _ in true }) { path in
                    path == staged.path ? EACCES : ApplicationQuarantine.removeMark(at: path)
                }
            }
        }
        #expect(!FileManager.default.fileExists(atPath: destination.path))
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: destination.deletingLastPathComponent().path)
        #expect(leftovers.isEmpty)
        let outcome = ApplicationQuarantine.release(in: plan.source, matchesRunningCode: { _ in true }) { path in
            path == plan.source.path ? EACCES : nil
        }
        #expect(outcome == .incomplete(releasedCount: 3, failedCount: 1, firstFailure: "/ errno=\(EACCES)"))
    }

    @Test("a copy that is not the running code keeps the download mark for Gatekeeper")
    func installKeepsQuarantineOnUnverifiedCopy() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let (plan, destination) = try quarantinedInstallPlan(in: root)

        let outcome = try ApplicationInstallationService.install(plan, stagingIdentifier: "unverified") { staged in
            ApplicationQuarantine.release(in: staged) { _ in false }
        }

        #expect(outcome == .keptUnverifiedCode)
        #expect(ApplicationQuarantine.quarantinedItems(in: destination).count == 4)
    }

    @Test("an unsigned bundle never counts as the running app's code")
    func unsignedBundleDoesNotMatchRunningCode() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let bundle = root.appendingPathComponent("ASTRA.app", isDirectory: true)
        try writeApplication(at: bundle, version: "0.1.36", marker: "unsigned")

        #expect(!ApplicationQuarantine.copyMatchesRunningCode(bundle))
        #expect(ApplicationQuarantine.release(in: bundle, matchesRunningCode: { _ in true }) == .notQuarantined)
    }

    @Test("an exact copy of the running code counts as the running app's code")
    func exactCopyOfRunningCodeMatches() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let running = try #require(Bundle.main.executableURL)
        let copy = root.appendingPathComponent(running.lastPathComponent)
        try FileManager.default.copyItem(at: running, to: copy)

        // Throws the step that failed, so a host where this doesn't hold says why.
        #expect(throws: Never.self) { try ApplicationQuarantine.verifyCopyMatchesRunningCode(copy) }
        #expect(ApplicationQuarantine.copyMatchesRunningCode(copy))
    }

    @Test("a validly signed build by the same signer is not the same code")
    func differentSignedBuildIsNotTheSameCode() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        // Two Apple-signed universal tools: both satisfy "anchor apple", only
        // one is the code being compared against.
        let trueCopy = root.appendingPathComponent("true")
        let falseCopy = root.appendingPathComponent("false")
        try FileManager.default.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"), to: trueCopy)
        try FileManager.default.copyItem(at: URL(fileURLWithPath: "/usr/bin/false"), to: falseCopy)
        var original: SecStaticCode?
        #expect(SecStaticCodeCreateWithPath(URL(fileURLWithPath: "/usr/bin/true") as CFURL, [], &original) == errSecSuccess)
        let expected = try #require(original.flatMap(ApplicationQuarantine.codeHash(of:)))

        #expect(throws: Never.self) { try ApplicationQuarantine.verify(trueCopy, matchesCodeHash: expected) }
        #expect(throws: ApplicationQuarantine.MatchFailure.differentCode) {
            try ApplicationQuarantine.verify(falseCopy, matchesCodeHash: expected)
        }
        #expect(!ApplicationQuarantine.copyMatchesRunningCode(trueCopy))
    }

    private func markQuarantined(_ bundle: URL) throws {
        let value = Array("0083;6b1b2487;Safari;".utf8)
        for path in [bundle.path] + (FileManager.default.subpaths(atPath: bundle.path) ?? []).map({ bundle.path + "/" + $0 }) {
            let status = value.withUnsafeBufferPointer {
                setxattr(path, ApplicationQuarantine.attributeName, $0.baseAddress, $0.count, 0, XATTR_NOFOLLOW)
            }
            #expect(status == 0)
        }
    }

    private func quarantinedInstallPlan(in root: URL) throws -> (ApplicationInstallationPlan, URL) {
        let source = root.appendingPathComponent("Install ASTRA.app", isDirectory: true)
        let destination = root.appendingPathComponent("Applications/ASTRA.app", isDirectory: true)
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try writeApplication(at: source, version: "0.1.36", marker: "downloaded")
        try markQuarantined(source)
        #expect(ApplicationQuarantine.quarantinedItems(in: source).count == 4)
        let plan = ApplicationInstallationPlan(
            source: source,
            destination: destination,
            sourceMetadata: try ApplicationBundleMetadata.read(from: source),
            replacesExistingCopy: false,
            existingVersion: nil,
            createsDestinationDirectory: false
        )
        return (plan, destination)
    }

    @Test("relaunch waits for the installer process to exit before opening the installed app")
    func relaunchWaitsForInstallerExit() {
        let destination = URL(fileURLWithPath: "/Applications/ASTRA.app")
        let command = ApplicationRelauncher.command(processID: 42, destination: destination)

        #expect(command.executableURL.path == "/bin/sh")
        #expect(command.arguments[1].contains("while kill -0 \"$1\""))
        #expect(command.arguments[1].contains("exec /usr/bin/open \"$2\""))
        #expect(command.arguments[3] == "42")
        #expect(command.arguments[4] == destination.path)
    }

    private func temporaryRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("astra-guided-installer-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func writeApplication(
        at url: URL,
        version: String,
        marker: String,
        bundleIdentifier: String = "com.coral.ASTRA"
    ) throws {
        let contents = url.appendingPathComponent("Contents", isDirectory: true)
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        let plist: [String: Any] = [
            "CFBundleDisplayName": "ASTRA",
            "CFBundleName": "ASTRA",
            "CFBundleShortVersionString": version,
            "CFBundleIdentifier": bundleIdentifier
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try data.write(to: contents.appendingPathComponent("Info.plist"), options: .atomic)
        try Data(marker.utf8).write(to: contents.appendingPathComponent("marker.txt"), options: .atomic)
    }

    private func marker(at applicationURL: URL) throws -> String {
        let data = try Data(contentsOf: applicationURL.appendingPathComponent("Contents/marker.txt"))
        return String(decoding: data, as: UTF8.self)
    }
}
