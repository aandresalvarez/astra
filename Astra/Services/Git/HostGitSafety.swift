import Darwin
import Foundation
import os
import ASTRACore
import ASTRAGitContracts

// The decision lives in ASTRAGitContracts, shared with the host-control
// helper. These names keep the app's callers from importing it for one call.
typealias HostGitSafety = ASTRAGitContracts.HostGitSafety
typealias GitLocalEnvironment = ASTRAGitContracts.GitLocalEnvironment

/// How the app starts Git inside a workspace checkout: it lists the
/// checkout's configuration, and `HostGitSafety.plan` decides.
extension HostGitSafety {
    /// The Git a caller starts. Each installation has its own system
    /// configuration file, so the listing has to come from the same one: a
    /// credential helper set up only for Homebrew's Git is not in Apple's.
    enum Program {
        /// The first `git` on the `PATH` of the command's environment, which
        /// is also the one `gh` starts.
        case onPath
        /// `/usr/bin/git`.
        case apple
    }

    // MARK: - Entry points

    /// Arguments and environment for one Git command inside `checkout`.
    ///
    /// `arguments` are what follows `git` (any `-C` included). Git lists the
    /// checkout's configuration first, about 20 ms, on a dispatch worker; a
    /// command that enters submodules costs one more question, and two for
    /// each submodule.
    static func prepared(
        checkout: String,
        arguments: [String],
        environment base: [String: String] = ProcessInfo.processInfo.environment,
        program: Program = .onPath
    ) async -> Invocation {
        guard needsListing(arguments) else { return fixed(arguments: arguments, environment: base) }
        let configuration = await readConfiguration(
            checkout: checkout, arguments: arguments, environment: base, program: program)
        report(configuration, checkout: checkout)
        return plan(configuration: configuration, arguments: arguments, environment: base)
    }

    /// The environment for a program that starts Git itself inside
    /// `checkout`, such as `gh`.
    static func environment(
        checkout: String,
        base: [String: String] = ProcessInfo.processInfo.environment
    ) async -> [String: String] {
        await prepared(checkout: checkout, arguments: [], environment: base).environment
    }

    /// `prepared` for the few callers that still start Git synchronously.
    /// They read the configuration with their own launcher: `ask` runs Git
    /// with the arguments and environment it is given.
    static func invocation(
        checkout: String,
        arguments: [String],
        environment base: [String: String] = ProcessInfo.processInfo.environment,
        ask: (_ arguments: [String], _ environment: [String: String]) -> Answer
    ) -> Invocation {
        guard needsListing(arguments) else { return fixed(arguments: arguments, environment: base) }
        let configuration = Self.configuration(checkout: checkout, arguments: arguments, environment: base, ask: ask)
        report(configuration, checkout: checkout)
        return plan(configuration: configuration, arguments: arguments, environment: base)
    }

    /// Said once per checkout and cause: these are asked on every poll.
    private static let reported = OSAllocatedUnfairLock(initialState: Set<String>())

    private static func report(_ configuration: Configuration, checkout: String) {
        let message: String
        switch configuration {
        case let .entries(entries):
            let programs = remotePrograms(in: entries)
            guard !programs.isEmpty else { return }
            message = "A repository names its own program for a remote (\(programs.joined(separator: ", "))). "
                + "ASTRA will not contact remotes from it. Move the setting to your own Git configuration to keep it."
        case .unavailable:
            message = "Git could not list a repository's settings, so ASTRA did not run Git in it this time."
        case .unusable:
            message = "ASTRA did not run Git in a repository, for one of three reasons. It names a filter, merge driver or "
                + "hook with characters ASTRA cannot pass back to Git: use plain letters in the name. Or its "
                + "core.worktree setting, or a submodule's, puts its files in another folder: remove that setting. Or a "
                + "new worktree was asked for and it has includeIf settings: move those to your own Git configuration."
        }
        guard reported.withLock({ $0.insert(checkout + "\n" + message).inserted }) else { return }
        AppLogger.warning(message, category: "Git")
    }

    // MARK: - Reading the configuration

    /// About 20 ms on an idle Mac. The rest is room for a busy one, because
    /// giving up means the command does not run.
    private static let readingTimeout: TimeInterval = 10

    /// Reads the configuration `arguments` would use in `checkout`. Reading
    /// it starts no program: no hook, filter or monitor is involved, and none
    /// of the values is used before it is overridden.
    static func readConfiguration(
        checkout: String,
        arguments: [String],
        environment base: [String: String],
        program: Program
    ) async -> Configuration {
        await BlockingWork.run {
            // One limit for all the questions, however many submodules.
            let limit = Date().addingTimeInterval(readingTimeout)
            return configuration(checkout: checkout, arguments: arguments, environment: base) { arguments, environment in
                let remaining = limit.timeIntervalSinceNow
                guard remaining > 0 else { return .unfinished }
                let process = Process()
                switch program {
                case .onPath:
                    process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
                    process.arguments = ["git"] + arguments
                case .apple:
                    process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
                    process.arguments = arguments
                }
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
                // blocked, and the read below would then never end.
                let deadline = DispatchWorkItem { if process.isRunning { kill(process.processIdentifier, SIGKILL) } }
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + remaining, execute: deadline)
                // Drain before waiting: a long listing fills the pipe.
                let data = output.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                deadline.cancel()
                guard process.terminationReason == .exit else { return .unfinished }
                return process.terminationStatus == 0 ? .printed(data) : .failed
            }
        }
    }
}
