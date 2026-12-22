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
    // MARK: - Entry points

    /// Arguments and environment for one Git command inside `checkout`.
    ///
    /// `arguments` are what follows `git` (any `-C` included). Git lists the
    /// checkout's configuration first, about 20 ms, on a dispatch worker.
    static func prepared(
        checkout: String,
        arguments: [String],
        environment base: [String: String] = ProcessInfo.processInfo.environment
    ) async -> Invocation {
        guard needsListing(arguments) else { return fixed(arguments: arguments, environment: base) }
        let configuration = await readConfiguration(checkout: checkout, environment: base)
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
    /// They list the configuration with their own launcher: `listing` runs
    /// Git with the arguments and environment it is given and returns what
    /// Git printed, or nil if Git failed.
    static func invocation(
        checkout: String,
        arguments: [String],
        environment base: [String: String] = ProcessInfo.processInfo.environment,
        listing: (_ arguments: [String], _ environment: [String: String]) -> Data?
    ) -> Invocation {
        guard needsListing(arguments) else { return fixed(arguments: arguments, environment: base) }
        let configuration = listing(listingArguments(checkout: checkout), baseEnvironment(base))
            .map(parse(listing:)) ?? .unavailable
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
            return
        case .unusable:
            message = "A repository has a Git setting whose name is not UTF-8, so ASTRA cannot override it. "
                + "ASTRA will not run Git in it."
        }
        guard reported.withLock({ $0.insert(checkout + "\n" + message).inserted }) else { return }
        AppLogger.warning(message, category: "Git")
    }

    // MARK: - Reading the configuration

    /// Longer than any healthy `git config --list`; a stalled mount is given
    /// up on, and the harmless defaults are used.
    private static let listingTimeout: TimeInterval = 5

    /// Lists the configuration Git would use in `checkout`. Reading
    /// configuration starts no program: no hook, filter or monitor is
    /// involved, and none of the values is used before it is overridden.
    static func readConfiguration(checkout: String, environment base: [String: String]) async -> Configuration {
        let arguments = listingArguments(checkout: checkout)
        let environment = baseEnvironment(base)
        return await BlockingWork.run {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            process.arguments = arguments
            process.environment = environment
            let output = Pipe()
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            process.standardInput = FileHandle.nullDevice
            do {
                try process.run()
            } catch {
                return .unavailable
            }
            let deadline = DispatchWorkItem { if process.isRunning { process.terminate() } }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + listingTimeout, execute: deadline)
            // Drain before waiting: a long listing fills the pipe.
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            deadline.cancel()
            guard process.terminationReason == .exit, process.terminationStatus == 0 else { return .unavailable }
            return parse(listing: data)
        }
    }
}
