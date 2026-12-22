import Foundation
import os
import ASTRACore

/// The one place that decides how ASTRA starts Git on the Mac inside a
/// workspace checkout.
///
/// A checkout's own Git settings (`.git/config`, `.git/config.worktree`, the
/// files they include, `.git/hooks`, and the attributes that pick a driver)
/// can name programs that Git runs as the macOS user. Anything that can write
/// the checkout can write those settings: an agent, a project's own setup
/// commands, or a container the checkout is mounted into. Without this, the
/// next `git status` ASTRA runs on the Mac would run that program outside the
/// container.
///
/// The rule: a program is run only if the person's own configuration names it
/// (Git's `system` and `global` scopes), never because the repository does.
/// Signing, the credential helper and the SSH command therefore keep working
/// as the person set them up, while the same keys written into the repository
/// are ignored.
///
/// How each kind of setting is handled, checked against Git 2.54:
///
/// - A setting where the last value wins (`core.fsmonitor`, `core.hooksPath`,
///   `core.sshCommand`, `core.askPass`, `gpg.*.program`, ...) is set again in
///   the environment (`GIT_CONFIG_COUNT`), which Git reads after every file.
///   The value is the person's own, or a harmless default when they have none.
/// - `credential.helper` is a list, so the list is emptied and the person's
///   own helpers are added back in their order.
/// - A filter or merge driver is named freely (`filter.<name>.clean`), so the
///   names the repository defines are read first with `git config --list` and
///   each one is set again. This is the one part that is not airtight: a name
///   added between that read and the command is not covered.
/// - An external diff or `textconv` program cannot be switched off by a
///   setting (an empty value makes Git fail), so `--no-ext-diff` and
///   `--no-textconv` are added to the commands that draw a diff.
/// - `core.gitProxy` and `remote.<name>.uploadpack` take the *first* value, so
///   the repository's would win. The proxy is switched off through
///   `GIT_PROXY_COMMAND`; a repository that names its own upload or receive
///   program is refused every transport instead.
///
/// The settings are passed in the environment, not as `-c` arguments, so they
/// also reach the Git commands that `gh` and Git itself start (submodules, a
/// lazy fetch).
enum HostGitSafety {
    struct Invocation: Equatable, Sendable {
        /// The caller's arguments, with the diff flags added where they apply.
        let arguments: [String]
        let environment: [String: String]
    }

    /// One line of `git config --list --show-scope`.
    struct ConfigEntry: Equatable, Sendable {
        let scope: String
        let key: String
        /// Nil for a key written with no `=`, which Git reads as true.
        let value: String?

        /// Git's `system` and `global` scopes: files only the person writes.
        var isProtected: Bool { scope == "system" || scope == "global" }
        /// Anything Git added from the command itself is ours, not a file's.
        var isRepository: Bool { !isProtected && scope != "command" }
    }

    /// What the checkout's configuration says, or why it could not be used.
    enum Configuration: Equatable, Sendable {
        case entries([ConfigEntry])
        /// Git could not list it. The harmless defaults are used and no
        /// credential helper runs.
        case unavailable
        /// The repository names a setting ASTRA cannot pass back to Git (not
        /// UTF-8), so it cannot be overridden. Git is not allowed to open the
        /// repository at all.
        case unusable
    }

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

    /// The fixed settings alone, with no listing: for a command that reads
    /// no file content, starts no merge and contacts no remote, so no filter,
    /// merge driver or helper is within its reach.
    static func fixed(
        arguments: [String],
        environment base: [String: String] = ProcessInfo.processInfo.environment
    ) -> Invocation {
        plan(configuration: .unavailable, arguments: arguments, environment: base)
    }

    /// `git config` only reads and writes configuration files.
    private static func needsListing(_ arguments: [String]) -> Bool {
        guard let command = commandIndex(in: arguments) else { return true }
        return arguments[command] != "config"
    }

    static func listingArguments(checkout: String) -> [String] {
        ["-C", checkout, "config", "--list", "--show-scope", "-z"]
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

    // MARK: - The decision

    static func plan(
        configuration: Configuration,
        arguments: [String],
        environment base: [String: String]
    ) -> Invocation {
        var environment = baseEnvironment(base)
        let entries: [ConfigEntry]
        switch configuration {
        case let .entries(listed):
            entries = listed
        case .unavailable:
            entries = []
        case .unusable:
            // `-C` and the working folder no longer choose the repository.
            environment["GIT_DIR"] = "/dev/null"
            entries = []
        }

        let repositoryProxy = entries.contains { $0.isRepository && $0.key == "core.gitproxy" }
        let ownProxy = entries.contains { $0.isProtected && $0.key == "core.gitproxy" }
        if repositoryProxy || (!ownProxy && environment["GIT_PROXY_COMMAND"] == nil) {
            environment["GIT_PROXY_COMMAND"] = ""
        }

        let settings = overrides(entries: entries, environment: environment)
        environment["GIT_CONFIG_COUNT"] = String(settings.count)
        for (index, setting) in settings.enumerated() {
            environment["GIT_CONFIG_KEY_\(index)"] = setting.key
            environment["GIT_CONFIG_VALUE_\(index)"] = setting.value
        }
        return Invocation(arguments: withoutDiffPrograms(arguments), environment: environment)
    }

    /// The ambient environment without anything that points Git at another
    /// repository or configuration, and with nothing that waits for a person.
    static func baseEnvironment(_ base: [String: String]) -> [String: String] {
        var environment = GitLocalEnvironment.scrubbing(base).filter {
            !$0.key.hasPrefix("GIT_CONFIG_KEY_") && !$0.key.hasPrefix("GIT_CONFIG_VALUE_")
        }
        environment["GIT_TERMINAL_PROMPT"] = "0"
        // The environment outranks `core.editor`, `sequence.editor` and
        // `core.pager`. ASTRA has no terminal for any of them.
        environment["GIT_EDITOR"] = "true"
        environment["GIT_SEQUENCE_EDITOR"] = "true"
        environment["GIT_PAGER"] = "cat"
        return environment
    }

    struct Setting: Equatable, Sendable {
        let key: String
        let value: String
    }

    /// Every setting Git is given again, in the order Git reads them.
    static func overrides(entries: [ConfigEntry], environment: [String: String]) -> [Setting] {
        func own(_ keys: String...) -> String? {
            entries.last { $0.isProtected && keys.contains($0.key) }.map { $0.value ?? "true" }
        }
        var settings: [Setting] = []
        func set(_ key: String, _ value: String) { settings.append(Setting(key: key, value: value)) }

        set("core.fsmonitor", fileMonitor(entries: entries))
        // Also what switches off `.git/hooks`: Git looks nowhere else.
        set("core.hookspath", own("core.hookspath") ?? "/dev/null")
        set("core.sshcommand", own("core.sshcommand") ?? defaultSSHCommand(environment))
        set("core.askpass", own("core.askpass") ?? "")
        // Run once per alternate during a fetch. Printing nothing only costs
        // the shortcut that skips objects the alternate already has.
        set("core.alternaterefscommand", own("core.alternaterefscommand") ?? "/usr/bin/true")
        let openPGP = own("gpg.program", "gpg.openpgp.program") ?? "gpg"
        set("gpg.program", openPGP)
        set("gpg.openpgp.program", openPGP)
        set("gpg.ssh.program", own("gpg.ssh.program") ?? "ssh-keygen")
        set("gpg.x509.program", own("gpg.x509.program") ?? "gpgsm")
        set("gpg.ssh.defaultkeycommand", own("gpg.ssh.defaultkeycommand") ?? "")
        // `ext::<command>` runs the command as the transport.
        set("protocol.ext.allow", own("protocol.ext.allow") ?? "never")

        // An empty value empties the list, URL-specific helpers included.
        set("credential.helper", "")
        for entry in entries where entry.isProtected && isCredentialHelper(entry.key) {
            set(entry.key, entry.value ?? "")
        }

        for name in names(in: entries, section: "filter", variables: ["clean", "smudge", "process"]) {
            for variable in ["clean", "smudge", "process"] {
                set("filter.\(name).\(variable)", own("filter.\(name).\(variable)") ?? "")
            }
            // A required filter with no program makes every command fail.
            set("filter.\(name).required", own("filter.\(name).required") ?? "false")
        }
        for name in names(in: entries, section: "merge", variables: ["driver"]) {
            set("merge.\(name).driver", own("merge.\(name).driver") ?? plainTextMergeDriver)
        }

        if !remotePrograms(in: entries).isEmpty {
            // Git keeps the first `uploadpack` it reads, so this cannot be
            // set again. No transport means the program is never started.
            set("protocol.allow", "never")
            for transport in ["file", "git", "ssh", "http", "https", "ftp", "ftps", "ext"] {
                set("protocol.\(transport).allow", "never")
            }
        }
        return settings
    }

    /// The `remote.<name>.uploadpack` and `receivepack` keys only the
    /// repository sets. Git keeps the person's own value when both exist.
    static func remotePrograms(in entries: [ConfigEntry]) -> [String] {
        let own = Set(entries.filter { $0.isProtected }.map(\.key))
        return entries.filter { $0.isRepository && isRemoteProgram($0.key) && !own.contains($0.key) }.map(\.key)
    }

    /// The built-in file monitor (`true`) is part of Git, so the repository
    /// may ask for it. A path is a program, and only the person's own counts.
    private static func fileMonitor(entries: [ConfigEntry]) -> String {
        if let last = entries.last(where: { $0.key == "core.fsmonitor" }),
           let flag = boolean(last.value ?? "true") {
            return flag ? "true" : "false"
        }
        if let own = entries.last(where: { $0.isProtected && $0.key == "core.fsmonitor" }) {
            return own.value ?? "true"
        }
        return "false"
    }

    private static func boolean(_ value: String) -> Bool? {
        switch value.lowercased() {
        case "true", "yes", "on", "1": return true
        case "false", "no", "off", "0", "": return false
        default: return nil
        }
    }

    /// What Git runs when `core.sshCommand` is not set at all.
    private static func defaultSSHCommand(_ environment: [String: String]) -> String {
        guard let program = environment["GIT_SSH"], !program.isEmpty else { return "ssh" }
        return "'" + program.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Git's own three-way text merge, which is what a file gets when its
    /// merge driver is not defined. A driver cannot be removed by setting it
    /// again, and an empty one would report every merge as clean.
    static let plainTextMergeDriver = "git merge-file --marker-size=%L -L ours -L base -L theirs %A %O %B"

    private static func isCredentialHelper(_ key: String) -> Bool {
        key == "credential.helper" || (key.hasPrefix("credential.") && key.hasSuffix(".helper"))
    }

    private static func isRemoteProgram(_ key: String) -> Bool {
        key.hasPrefix("remote.") && (key.hasSuffix(".uploadpack") || key.hasSuffix(".receivepack"))
            && key.split(separator: ".").count >= 3
    }

    /// The `<name>` of every `section.<name>.<variable>` the repository sets,
    /// in the order first seen. Git lowercases the section and the variable
    /// and leaves the name as written.
    private static func names(in entries: [ConfigEntry], section: String, variables: [String]) -> [String] {
        var seen: Set<String> = []
        var names: [String] = []
        for entry in entries where entry.isRepository && entry.key.hasPrefix(section + ".") {
            for variable in variables where entry.key.hasSuffix("." + variable) {
                let name = String(entry.key.dropFirst(section.count + 1).dropLast(variable.count + 1))
                // `merge.driver` alone has no name between the two.
                guard entry.key.count > section.count + variable.count + 2, !name.isEmpty else { continue }
                if seen.insert(name).inserted { names.append(name) }
            }
        }
        return names
    }

    // MARK: - Arguments

    /// Commands that draw a diff, and so would start `diff.external`, a
    /// `diff.<name>.command` or a `textconv` program.
    private static let diffCommands: Set<String> = [
        "diff", "diff-files", "diff-index", "diff-tree", "format-patch", "log", "range-diff", "show", "whatchanged"
    ]
    private static let textConversionCommands: Set<String> = ["annotate", "blame"]
    /// Options before the command that take their value as the next word.
    private static let optionsWithValue: Set<String> = [
        "-C", "-c", "--git-dir", "--work-tree", "--namespace", "--super-prefix", "--config-env", "--attr-source",
        "--exec-path"
    ]

    static func withoutDiffPrograms(_ arguments: [String]) -> [String] {
        guard let index = commandIndex(in: arguments) else { return arguments }
        let command = arguments[index]
        let flags: [String]
        if diffCommands.contains(command) {
            flags = ["--no-ext-diff", "--no-textconv"]
        } else if textConversionCommands.contains(command) {
            flags = ["--no-textconv"]
        } else {
            return arguments
        }
        var result = arguments
        result.insert(contentsOf: flags.filter { !arguments.contains($0) }, at: index + 1)
        return result
    }

    static func commandIndex(in arguments: [String]) -> Int? {
        var index = 0
        while index < arguments.count {
            let argument = arguments[index]
            if optionsWithValue.contains(argument) {
                index += 2
            } else if argument.hasPrefix("-") {
                index += 1
            } else {
                return index
            }
        }
        return nil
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

    /// `scope NUL key LF value NUL`, repeated. A key has no line feed; a value
    /// may.
    static func parse(listing: Data) -> Configuration {
        var entries: [ConfigEntry] = []
        var fields = listing.split(separator: 0, omittingEmptySubsequences: false)[...]
        if fields.last?.isEmpty == true { fields = fields.dropLast() }
        guard fields.count.isMultiple(of: 2) else { return .unavailable }
        while let scopeField = fields.popFirst(), let entryField = fields.popFirst() {
            let scope = String(decoding: scopeField, as: UTF8.self)
            let keyField: Data.SubSequence
            let value: String?
            if let separator = entryField.firstIndex(of: 0x0A) {
                keyField = entryField[..<separator]
                value = String(decoding: entryField[entryField.index(after: separator)...], as: UTF8.self)
            } else {
                keyField = entryField
                value = nil
            }
            guard let key = String(data: Data(keyField), encoding: .utf8) else {
                // The person's own odd key is theirs to keep; the
                // repository's cannot be named back to Git to override it.
                if scope == "system" || scope == "global" { continue }
                return .unusable
            }
            entries.append(ConfigEntry(scope: scope, key: key, value: value))
        }
        return .entries(entries)
    }
}
