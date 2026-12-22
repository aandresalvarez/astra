import ASTRAGitContracts
import Darwin
import Foundation

/// The environment for the command-line tools the agent reaches through
/// ASTRA: `gh`, `gcloud` and `bq`.
///
/// `gh` starts Git itself in the workspace folder (to find the repository, its
/// remotes and the current branch), on the Mac and outside the agent's
/// container or sandbox, and so do some `gcloud` commands. That checkout's own
/// settings can name programs for Git to run, so these tools are given the
/// same settings as every Git command ASTRA starts: `HostGitSafety` decides
/// them, and this only lists the configuration for it.
enum HostControlGitSafety {
    /// Longer than any healthy `git config --list`.
    private static let listingTimeout: TimeInterval = 5

    /// The complete environment for a program that starts Git in `directory`;
    /// empty means the folder this process is in.
    ///
    /// Unlike the app, a listing that fails keeps Git out of the repository:
    /// every `gh` read exposed here also works with `--repo OWNER/REPO`.
    static func environment(directory: String, base: [String: String]) -> [String: String] {
        var configuration = HostGitSafety.Configuration.unusable
        if let listing = list(directory: directory, environment: HostGitSafety.baseEnvironment(base)),
           case let .entries(entries) = HostGitSafety.parse(listing: listing) {
            configuration = .entries(entries)
        }
        return HostGitSafety.plan(configuration: configuration, arguments: [], environment: base).environment
    }

    /// The bytes are kept as Git wrote them: the shared process runner caps
    /// its output and replaces what is not UTF-8, and either would hide a
    /// setting. The same `git` as `gh` finds, so both read the same files.
    private static func list(directory: String, environment: [String: String]) -> Data? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["git"] + HostGitSafety.listingArguments(checkout: directory)
        process.environment = environment
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return nil
        }
        // SIGKILL: a child started from a dispatch worker can have SIGTERM
        // blocked.
        let deadline = DispatchWorkItem { if process.isRunning { kill(process.processIdentifier, SIGKILL) } }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + listingTimeout, execute: deadline)
        // Drain before waiting: a long listing fills the pipe.
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        deadline.cancel()
        guard process.terminationReason == .exit, process.terminationStatus == 0 else { return nil }
        return data
    }
}
