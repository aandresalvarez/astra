import Foundation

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
/// - A filter, a merge driver or a hook in the configuration is named freely
///   (`filter.<name>.clean`, `hook.<name>.command`), so the names the
///   repository defines are read first with `git config --list` and each one
///   is set again. This is the one part that is not airtight: a name added
///   between that read and the command is not covered.
/// - `submodule.<name>.update` may be `!<command>`. The repository's command
///   becomes `checkout`; its other values name no program and stay. A
///   submodule's own submodules need nothing here: a new worktree clones
///   each one, and Git refuses a command that comes from `.gitmodules`.
/// - An external diff or `textconv` program cannot be switched off by a
///   setting (an empty value makes Git fail), so `--no-ext-diff` and
///   `--no-textconv` are added to the commands that draw a diff.
///   `diff.submodule` is set to `short`: with `diff`, Git draws a submodule's
///   changes with a second `git diff` that does not get those options.
/// - Git enters submodules, whose own configuration can name all of the
///   above. Their names are read too, see `HostGitSafetyReading.swift`.
/// - `core.gitProxy` and `remote.<name>.uploadpack` take the *first* value, so
///   the repository's would win. The proxy is switched off through
///   `GIT_PROXY_COMMAND`; a repository that names its own upload or receive
///   program is refused every transport instead.
///
/// - `core.worktree` names no program but moves the folder a checkout writes
///   to, which could be the person's home. Git is kept out of a repository
///   when it is not the one Git finds from that folder.
///
/// A test lists every setting Git documents and fails when one that sounds
/// like a program is not accounted for, so a new Git cannot add one unseen.
///
/// The settings are passed in the environment, not as `-c` arguments, so they
/// also reach the Git commands that `gh` and Git itself start (submodules, a
/// lazy fetch).
///
/// This package holds the decision only, because two separate programs need
/// the same one: the app, and the host-control helper that runs the agent's
/// relayed `gh`. Each lists the configuration with its own launcher.
public enum HostGitSafety {
    public struct Invocation: Equatable, Sendable {
        /// The caller's arguments, with the diff flags added where they apply.
        public let arguments: [String]
        public let environment: [String: String]
    }

    /// One line of `git config --list --show-scope`.
    public struct ConfigEntry: Equatable, Sendable {
        public let scope: String
        public let key: String
        /// Nil for a key written with no `=`, which Git reads as true.
        public let value: String?

        public init(scope: String, key: String, value: String?) {
            self.scope = scope
            self.key = key
            self.value = value
        }

        /// Git's `system` and `global` scopes: files only the person writes.
        public var isProtected: Bool { scope == "system" || scope == "global" }
        /// Anything Git added from the command itself is ours, not a file's.
        public var isRepository: Bool { !isProtected && scope != "command" }
    }

    /// What the checkout's configuration says, or why it could not be used.
    public enum Configuration: Equatable, Sendable {
        case entries([ConfigEntry])
        /// Git could not list it, so nobody knows which programs it names.
        /// Git is not allowed to open the repository.
        case unavailable
        /// The repository names a setting ASTRA cannot pass back to Git
        /// unchanged, so it cannot be overridden, or works on files outside
        /// its own folder. Git is not allowed to open the repository.
        case unusable
    }

    /// The fixed settings alone, with no listing: for a command that reads
    /// no file content, starts no merge and contacts no remote, so no filter,
    /// merge driver or helper is within its reach.
    public static func fixed(
        arguments: [String],
        environment base: [String: String] = ProcessInfo.processInfo.environment
    ) -> Invocation {
        plan(configuration: .entries([]), arguments: arguments, environment: base)
    }

    /// `git config` only reads and writes configuration files.
    public static func needsListing(_ arguments: [String]) -> Bool {
        guard let command = commandIndex(in: arguments) else { return true }
        return arguments[command] != "config"
    }

    static let listing = ["config", "--list", "--show-scope", "-z"]

    static func listingArguments(checkout: String) -> [String] {
        ["-C", checkout] + listing
    }

    // MARK: - The decision

    public static func plan(
        configuration: Configuration,
        arguments: [String],
        environment base: [String: String]
    ) -> Invocation {
        var environment = baseEnvironment(base)
        let entries: [ConfigEntry]
        switch configuration {
        case let .entries(listed):
            entries = listed
        case .unavailable, .unusable:
            // `-C` and the working folder no longer choose the repository.
            environment["GIT_DIR"] = "/dev/null"
            entries = []
        }

        let repositoryProxy = entries.contains { $0.isRepository && $0.key == "core.gitproxy" }
        let ownProxy = entries.contains { $0.isProtected && $0.key == "core.gitproxy" }
        if repositoryProxy || (!ownProxy && environment["GIT_PROXY_COMMAND"] == nil) {
            environment["GIT_PROXY_COMMAND"] = ""
        }

        if !remotePrograms(in: entries).isEmpty {
            // Git keeps the first `uploadpack` it reads, so it cannot be set
            // again, and an empty `vcs` is a fault. No transport means the
            // program is never started. This list outranks every
            // `protocol.*.allow`, in a file or inherited.
            environment["GIT_ALLOW_PROTOCOL"] = ""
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
    public static func baseEnvironment(_ base: [String: String]) -> [String: String] {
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

    public struct Setting: Equatable, Sendable {
        public let key: String
        public let value: String

        public init(key: String, value: String) {
            self.key = key
            self.value = value
        }
    }

    /// Every setting Git is given again, in the order Git reads them.
    public static func overrides(entries: [ConfigEntry], environment: [String: String]) -> [Setting] {
        func own(_ keys: String...) -> String? {
            entries.last { entry in entry.isProtected && keys.contains { sameKey($0, entry.key) } }
                .map { $0.value ?? "true" }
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
        set("diff.submodule", "short")
        // Git keeps the repository of a submodule that is not checked out.
        // With these on, a checkout, reset, pull or fetch opens it with its
        // own configuration, which nobody has read.
        set("submodule.recurse", "false")
        set("fetch.recursesubmodules", "false")
        if entries.contains(where: { $0.isRepository && $0.key == "gc.recentobjectshook" }) {
            // A list Git runs in full while it packs, so it cannot be set
            // again. A commit or fetch then starts no packing.
            set("maintenance.auto", "false")
            set("gc.auto", "0")
        }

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
        for name in names(in: entries, section: "hook", variables: ["command"]) {
            // `core.hooksPath` does not reach a hook the configuration names.
            if let command = own("hook.\(name).command") {
                set("hook.\(name).command", command)
            } else {
                set("hook.\(name).enabled", "false")
            }
        }
        for name in submodulesWithCommand(in: entries) {
            set("submodule.\(name).update", own("submodule.\(name).update") ?? "checkout")
        }
        return settings
    }

    /// The `remote.<name>.uploadpack`, `receivepack` and `vcs` keys a
    /// repository sets; the last one names a `git-remote-<value>` program. The
    /// person's own value for the same remote does not clear one: it may apply
    /// to the checkout only (`includeIf`), and not to the submodule that names
    /// the program.
    public static func remotePrograms(in entries: [ConfigEntry]) -> [String] {
        entries.filter { $0.isRepository && isRemoteProgram($0.key) }.map(\.key)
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
    public static let plainTextMergeDriver = "git merge-file --marker-size=%L -L ours -L base -L theirs %A %O %B"

    private static func isCredentialHelper(_ key: String) -> Bool {
        key == "credential.helper" || name(in: key, section: "credential", variable: "helper") != nil
    }

    private static func isRemoteProgram(_ key: String) -> Bool {
        ["uploadpack", "receivepack", "vcs"].contains { name(in: key, section: "remote", variable: $0) != nil }
    }

    /// Git compares names byte by byte. Swift calls two spellings of `é`, or
    /// `K` and the Kelvin sign, the same string.
    private static func sameKey(_ one: String, _ other: String) -> Bool {
        one.utf8.elementsEqual(other.utf8)
    }

    /// The `<name>` in `section.<name>.<variable>`, which may be empty:
    /// `[filter ""]` is a filter Git runs. Nil for another key, or one with
    /// no name (`merge.driver`). Git lowercases the section and the variable
    /// and leaves the name as written. Read as bytes, because a name that
    /// starts with a combining mark joins the dot before it in a `String`.
    private static func name(in key: String, section: String, variable: String) -> String? {
        let bytes = Array(key.utf8)
        let prefix = Array((section + ".").utf8)
        let suffix = Array(("." + variable).utf8)
        guard bytes.count >= prefix.count + suffix.count,
              bytes.starts(with: prefix), bytes.suffix(suffix.count).elementsEqual(suffix) else { return nil }
        return String(decoding: bytes[prefix.count..<(bytes.count - suffix.count)], as: UTF8.self)
    }

    /// The name of every filter, merge driver or hook the repository gives a
    /// program, in the order first seen.
    private static func names(in entries: [ConfigEntry], section: String, variables: [String]) -> [String] {
        var seen: Set<[UInt8]> = []
        return entries.filter(\.isRepository).flatMap { entry in
            variables.compactMap { name(in: entry.key, section: section, variable: $0) }
        }.filter { seen.insert(Array($0.utf8)).inserted }
    }

    /// The submodules a repository names an update command for. A later value
    /// that is no command does not count, because it may come from another
    /// repository: a submodule can use the same name.
    private static func submodulesWithCommand(in entries: [ConfigEntry]) -> [String] {
        names(
            in: entries.filter { $0.value?.utf8.first == UInt8(ascii: "!") },
            section: "submodule", variables: ["update"]
        )
    }

    /// Whether each name `overrides` has to give back to Git arrives as the
    /// repository wrote it. `Process` rewrites accented letters in the
    /// environment (`é` becomes `e` and an accent), and Git would then see
    /// another name and still run the repository's program.
    private static func canNameBack(_ entries: [ConfigEntry]) -> Bool {
        let names = names(in: entries, section: "filter", variables: ["clean", "smudge", "process"])
            + names(in: entries, section: "merge", variables: ["driver"])
            + names(in: entries, section: "hook", variables: ["command"])
            + submodulesWithCommand(in: entries)
        return names.allSatisfy { $0.utf8.allSatisfy { $0 < 0x80 } }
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

    public static func withoutDiffPrograms(_ arguments: [String]) -> [String] {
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
        // Always added, even when the word is already there: it may be a file
        // of that name after `--`. Git accepts the option twice.
        var result = arguments
        result.insert(contentsOf: flags, at: index + 1)
        return result
    }

    public static func commandIndex(in arguments: [String]) -> Int? {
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

    // MARK: - The listing

    /// `scope NUL key LF value NUL`, repeated. A key has no line feed; a value
    /// may.
    public static func parse(listing: Data) -> Configuration {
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
        return canNameBack(entries) ? .entries(entries) : .unusable
    }
}
