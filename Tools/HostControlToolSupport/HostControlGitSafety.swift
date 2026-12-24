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
    /// For all the questions together, however many submodules.
    private static let readingTimeout: TimeInterval = 10

    /// The complete environment for a program that starts Git in `directory`;
    /// empty means the folder this process is in.
    ///
    /// When it cannot be read, Git is kept out of the repository: every `gh`
    /// read exposed here also works with `--repo OWNER/REPO`.
    static func environment(directory: String, base: [String: String]) -> [String: String] {
        let limit = Date().addingTimeInterval(readingTimeout)
        // The bytes are kept as Git wrote them: the shared process runner caps
        // its output and replaces what is not UTF-8, and either would hide a
        // setting. The same `git` as `gh` finds, so both read the same files.
        let configuration = HostGitSafety.configuration(
            checkout: directory, arguments: [], environment: base
        ) { arguments, environment in
            let remaining = limit.timeIntervalSinceNow
            guard remaining > 0 else { return .unfinished }
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            process.arguments = ["git"] + arguments
            process.environment = environment
            let output = Pipe()
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            process.standardInput = FileHandle.nullDevice
            do {
                try process.run()
            } catch {
                return .unfinished
            }
            // SIGKILL: a child started from a dispatch worker can have SIGTERM
            // blocked.
            let deadline = DispatchWorkItem { if process.isRunning { kill(process.processIdentifier, SIGKILL) } }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + remaining, execute: deadline)
            // Drain before waiting: a long listing fills the pipe.
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            deadline.cancel()
            guard process.terminationReason == .exit else { return .unfinished }
            return process.terminationStatus == 0 ? .printed(data) : .failed
        }
        return HostGitSafety.plan(configuration: configuration, arguments: [], environment: base).environment
    }
}
