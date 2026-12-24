import Foundation
import ASTRACore

/// Hands Google Cloud's own sign-in to Terminal and waits for its result, the
/// Application Default Credentials file that containers are given.
struct GoogleCloudSignIn: Sendable {
    enum Outcome: Equatable, Sendable {
        case signedIn
        case notInstalled
        /// Terminal could not be told what to run, so the person pastes it.
        case needsCommand(String)
        case timedOut
    }

    var homeDirectory = FileManager.default.homeDirectoryForCurrentUser.path
    var launcher: any TerminalCommandLaunching = TerminalAppLauncher()
    var detectExecutable: @Sendable (String) -> String = { RuntimePathResolver.detectExecutablePath(named: $0) }
    var checks = 150
    var interval: Duration = .seconds(2)

    static func command(gcloudPath: String) -> String {
        RuntimeRemediationCatalog.shellQuoted(gcloudPath) + " auth application-default login"
    }

    func run(needsCommand: @MainActor @Sendable (String) -> Void = { _ in }) async -> Outcome {
        let gcloud = detectExecutable("gcloud")
        guard !gcloud.isEmpty else { return .notInstalled }
        let command = Self.command(gcloudPath: gcloud)
        let before = signedInAt()
        var wasLaunched = true
        do { try await launcher.launchInTerminal(command: command) } catch {
            wasLaunched = false
            launcher.openTerminalApp()
            await needsCommand(command)
        }
        for _ in 0..<checks {
            guard (try? await Task.sleep(for: interval)) != nil else { break }
            if let now = signedInAt(), now != before { return .signedIn }
        }
        return wasLaunched ? .timedOut : .needsCommand(command)
    }

    private func signedInAt() -> Date? {
        let file = (ExecutionEnvironmentCredentialProjection.defaultGCPADCHostPath(homeDirectory: homeDirectory) as NSString)
            .appendingPathComponent(ExecutionEnvironmentCredentialProjection.gcpADCFileName)
        return (try? FileManager.default.attributesOfItem(atPath: file))?[.modificationDate] as? Date
    }
}
